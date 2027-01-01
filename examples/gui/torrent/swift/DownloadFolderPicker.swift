import AppKit
import SwiftUI

@MainActor
private func downloadFolderPanel(at path: String) -> NSOpenPanel {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    let expanded = (path as NSString).expandingTildeInPath
    if expanded.hasPrefix("/") {
        panel.directoryURL = URL(fileURLWithPath: expanded, isDirectory: true)
    }
    return panel
}

/// The Add sheet and Settings have separate drafts.
struct DownloadFolderPicker: View {
    let store: GUIStore
    var perTransfer = false
    @StateObject private var panels = TorrentPanels()

    var body: some View {
        Button("Choose…", action: chooseFolder)
            .fixedSize()
            .accessibilityLabel("Choose download folder")
            .background(TorrentPanelAnchor(panels: panels).frame(width: 0, height: 0))
    }

    private func chooseFolder() {
        let panel = downloadFolderPanel(at: perTransfer ? store.state.addDownloadDir : store.state.downloadDir)
        panel.title = "Choose Download Folder"
        panel.prompt = "Choose"

        panels.present(panel) { url in
            guard perTransfer ? store.state.showAddTorrent : store.state.showSettings else { return }
            Self.applySelection(url, to: &store.state, perTransfer: perTransfer)
        }
    }

    static func applySelection(_ url: URL, to draft: inout GUIState, perTransfer: Bool = false) {
        if perTransfer {
            draft.addDownloadDir = url.path
            draft.addError = ""
        } else {
            draft.downloadDir = url.path
            draft.settingsError = ""
        }
    }
}

/// Empty paths disable these options independently. The matching Nim route
/// resolves the saved default at admission, including background imports.
struct CompletionFolders: Equatable {
    let working: String
    let completed: String

    init?(_ state: GUIState, readOnly: Bool) {
        guard !readOnly, !state.incompleteDir.isEmpty || !state.completedDir.isEmpty else { return nil }
        if state.addDownloadDir != state.downloadDir {
            func normalized(_ path: String) -> String? {
                let expanded = (path as NSString).expandingTildeInPath
                guard expanded.hasPrefix("/") else { return nil }
                return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
            }
            guard let folder = normalized(state.addDownloadDir), folder == normalized(state.downloadDir) else {
                return nil
            }
        }
        working = state.incompleteDir.isEmpty ? state.downloadDir : state.incompleteDir
        completed = state.completedDir.isEmpty ? state.downloadDir : state.completedDir
    }
}

struct CompletionFolderSettings: View {
    let store: GUIStore
    @ObservedObject var draft: SettingsDraft
    @StateObject private var panels = TorrentPanels()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            folder("Incomplete", value: store.setting(\.incompleteDir))
            folder("Completed", value: store.setting(\.completedDir))
            Text(store.state.incompleteDir.isEmpty && store.state.completedDir.isEmpty
                 ? "New torrents use the default folder above. Choose a separate folder for downloads in progress or for finished files."
                 : "New torrents using the default folder move after the selected files are verified. Existing transfers, custom destinations and read-only seeds keep their folders.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .background(TorrentPanelAnchor(panels: panels).frame(width: 0, height: 0))
    }

    private func folder(_ label: String, value: Binding<String>) -> some View {
        let path = value.wrappedValue
        let fallback = store.state.downloadDir
        return HStack(spacing: 12) {
            Text(label).frame(width: 84, alignment: .leading)
            Text(path.isEmpty ? "Default folder" : path)
                .foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
                .help(path.isEmpty ? fallback : path)
                .accessibilityLabel(label + " folder")
                .accessibilityValue(path.isEmpty ? fallback : path)
            Spacer(minLength: 0)
            if !path.isEmpty {
                Button {
                    value.wrappedValue = ""
                    store.state.settingsError = ""
                } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.plain)
                .help("Use the default folder for \(label.lowercased()) downloads")
                .accessibilityLabel("Reset \(label.lowercased()) folder")
            }
            Button("Choose…") {
                let panel = downloadFolderPanel(at: path.isEmpty ? fallback : path)
                panel.title = "Choose \(label) Download Folder"
                panel.prompt = "Choose"
                panels.present(panel) { url in
                    guard store.state.showSettings else { return }
                    value.wrappedValue = url.path
                    store.state.settingsError = ""
                }
            }
            .fixedSize()
            .accessibilityLabel("Choose \(label.lowercased()) folder")
        }
    }
}

/// The bridge takes the parent. Storage appends the name from verified
/// metadata for both single-file and multi-file torrents.
struct TorrentLocationChoice: Identifiable {
    var id: Int { torrent.id }
    let torrent: Torrent
    let parent: URL
    let sameFolder: Bool
    let destination: String?

    init(torrent: Torrent, parent: URL) {
        self.torrent = torrent
        self.parent = parent
        // Compute once per choice. The worker also checks resolved paths and
        // drive identities, including symlinks the displayed paths can hide.
        sameFolder = (torrent.downloadDir as NSString).standardizingPath == parent.standardizedFileURL.path
        if torrent.hasMetadata, !torrent.name.isEmpty, torrent.name != ".", torrent.name != "..",
           !torrent.name.contains("/") {
            destination = parent.appendingPathComponent(torrent.name, isDirectory: false).path
        } else {
            destination = nil
        }
    }

    var wouldNest: Bool {
        destination != nil && parent.lastPathComponent.localizedCaseInsensitiveCompare(torrent.name) == .orderedSame
    }

    var preview: String { destination ?? parent.path }
    var canMove: Bool {
        torrent.seedSource.isEmpty && !sameFolder && destination != nil && [40, 64].contains(torrent.infoHash.utf8.count)
    }

    func matches(_ row: Torrent) -> Bool {
        LibraryTransferIdentity(torrent).matches(row) && row.canRevise &&
            row.downloadDir == torrent.downloadDir && row.name == torrent.name &&
            row.seedSource == torrent.seedSource && row.metainfoPath == torrent.metainfoPath
    }

    func action(moveData: Bool) -> GUIAction {
        .changeTorrentLocation(torrentId: torrent.id, path: parent.path, moveData: moveData)
    }
}

/// Every destination is reviewed before a single batch action reaches the
/// bridge. The worker applies its normal checks separately to each transfer.
struct TorrentLocationPlan: Identifiable {
    let choices: [TorrentLocationChoice]
    private let offsetsByID: [Int: Int]
    let duplicateDestination: Bool
    let relinkOnly: Bool
    let includesOriginals: Bool
    let includesCurrentFolder: Bool
    let wouldNest: Bool
    let canMove: Bool
    let canCheckBatch: Bool
    var id: Int { choices[0].id }
    var many: Bool { choices.count > 1 }

    init(rows: [Torrent], parent: URL, relinkOnly: Bool = false) {
        self.relinkOnly = relinkOnly
        precondition(!rows.isEmpty)
        choices = rows.map { TorrentLocationChoice(torrent: $0, parent: parent) }
        offsetsByID = Dictionary(rows.indices.map { (rows[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        // Match the engine's macOS reservation keys, including canonical
        // equivalents and case folds that change the number of characters.
        let paths = choices.compactMap { choice in
            choice.destination?.folding(options: .caseInsensitive, locale: nil)
        }
        duplicateDestination = Set(paths).count != paths.count
        // The review is immutable. Progress updates only need to validate
        // the live rows, without rebuilding every path and advisory.
        includesOriginals = choices.contains { !$0.torrent.seedSource.isEmpty }
        includesCurrentFolder = choices.contains(where: \.sameFolder)
        wouldNest = !relinkOnly && choices.contains(where: \.wouldNest)
        canMove = !relinkOnly && !duplicateDestination && choices.allSatisfy(\.canMove)
        canCheckBatch = choices.count > 1 && !relinkOnly && paths.count == choices.count &&
            rows.allSatisfy { [40, 64].contains($0.infoHash.utf8.count) }
    }

    func matches(_ rows: [Torrent]) -> Bool {
        guard !duplicateDestination, offsetsByID.count == choices.count, rows.count >= choices.count else { return false }
        if !many { return rows.contains(where: choices[0].matches) }
        var remaining = offsetsByID
        for row in rows {
            guard let offset = remaining.removeValue(forKey: row.id) else { continue }
            guard choices[offset].matches(row) else { return false }
            if remaining.isEmpty { return true }
        }
        return false
    }

    func action(moveData: Bool) -> GUIAction {
        if relinkOnly { return .library(choices.map(\.id), "drive-relink", choices[0].parent.path) }
        if !many { return choices[0].action(moveData: moveData) }
        return .library(choices.map(\.id), moveData ? "move" : "locate", choices[0].parent.path)
    }
}

extension GUIStore {
    @MainActor static func libraryScene() -> GUIStore {
        let store = GUIStore()
        store.libraryWindow.setCovered(true, in: store)
        return store
    }
}

/// The single library scene can close while menu items, playback or
/// independent panels keep the same store. Only the current attachment
/// may suspend it. Reconcile the bridge before waking any view observers.
@MainActor @Observable
final class SwellLibraryWindow {
    private(set) var covered = false
    @ObservationIgnored var attachment: UUID?
    @ObservationIgnored private var suspended = false

    // At login the window can be hidden before the bridge starts. Either
    // order must suspend it exactly once, without starting it ourselves.
    func suspendIfNeeded(in store: GUIStore) {
        guard covered, !suspended, store.libraryWindow === self, store.state.pollActive,
              SwellStoreLifetime.active(store) else { return }
        suspended = true
        store.send(.suspendLibraryDisplay)
    }

    func setCovered(_ hidden: Bool, in store: GUIStore) {
        guard store.libraryWindow === self, covered != hidden, SwellStoreLifetime.active(store) else { return }
        if hidden {
            covered = true
            suspendIfNeeded(in: store)
        } else {
            if suspended && store.state.pollActive {
                // Drain the pending background batch before revealing a
                // full baseline. Keep every observer asleep for both.
                store.send(.poll)
                store.send(.resumeLibraryDisplay)
            }
            suspended = false
            covered = false
        }
    }
}

/// Query the actual host at presentation time. Neither the focused window
/// nor the key window is necessarily the library after dismissing a sheet.
struct TorrentLocationAnchor: NSViewRepresentable {
    let store: GUIStore
    let location: TorrentLocationFlow

    final class Anchor: NSView {
        weak var store: GUIStore?
        let token = UUID()
        private var scheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
                             NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
                    center.addObserver(self, selector: #selector(refresh(_:)), name: name, object: window)
                }
                for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                    center.addObserver(self, selector: #selector(refresh(_:)), name: name, object: NSApp)
                }
            }
            refresh()
        }

        @objc private func refresh(_ note: Notification? = nil) {
            guard !scheduled else { return }
            scheduled = true
            // Attachment and removal can happen inside a view update. Sample
            // the final state once, even if AppKit emitted several notices.
            DispatchQueue.main.async { [weak self, weak store, token] in
                self?.scheduled = false
                guard let store, store.libraryWindow.attachment == token else { return }
                let window = self?.window
                let visible = window?.isVisible == true && window?.isMiniaturized == false &&
                    window?.occlusionState.contains(.visible) == true && !NSApp.isHidden
                store.libraryWindow.setCovered(!visible, in: store)
            }
        }

        func attach(_ store: GUIStore, to location: TorrentLocationFlow) {
            location.anchor = self
            guard self.store !== store || store.libraryWindow.attachment != token else { return }
            self.store = store
            store.libraryWindow.attachment = token
            refresh()
        }
    }

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor(frame: .zero)
        view.attach(store, to: location)
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) {
        view.attach(store, to: location)
    }
}

/// Lives on the main window, so menu dismissal, row recycling and progress
/// updates cannot tear down the pending confirmation. Never nest modal loops.
@MainActor
final class TorrentLocationFlow: ObservableObject {
    @Published private(set) var busy = false
    @Published var choice: TorrentLocationPlan?
    weak var anchor: NSView?
    private weak var store: GUIStore?
    private var targets = LibraryTargets([])
    private var retry: String?

    private var current: [Torrent]? {
        guard let store, SwellStoreLifetime.active(store), let rows = targets.resolve(in: store.state.torrents),
              rows.allSatisfy(\.canRevise) else { return nil }
        return rows
    }

    func start(_ torrent: Torrent, in store: GUIStore) {
        start([torrent], in: store)
    }

    func start(_ rows: [Torrent], in store: GUIStore) {
        guard SwellStoreLifetime.active(store), !busy, let torrent = rows.first, rows.allSatisfy(\.canRevise) else { return }
        busy = true
        self.store = store
        targets = LibraryTargets(rows)
        // Let AppKit end menu tracking before attaching a document sheet.
        DispatchQueue.main.async { self.choose(at: torrent.downloadDir) }
    }

    // Finder supplied the proposed roots. Review them using the same sheet
    // and identity checks, without offering any operation that moves files.
    func review(_ rows: [Torrent], parent: URL, in store: GUIStore) {
        guard SwellStoreLifetime.active(store), !busy, !rows.isEmpty, rows.allSatisfy(\.canRevise) else { return }
        busy = true
        self.store = store
        targets = LibraryTargets(rows)
        choice = TorrentLocationPlan(rows: rows, parent: parent, relinkOnly: true)
    }

    private func choose(at path: String) {
        guard let window = anchor?.window, let rows = current else { finish(); return }
        let panel = downloadFolderPanel(at: path)
        let originals = rows.contains { !$0.seedSource.isEmpty }
        panel.title = originals ? "Locate Existing Files" : "Change Download Folder"
        panel.canCreateDirectories = !originals
        panel.prompt = "Continue"
        let target = rows.count == 1 ? "“\(rows[0].name)”" : "\(rows.count) transfers"
        panel.message = "Choose the parent folder for \(target). You’ll review the destination before anything changes."
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            let url = panel?.url
            // The completion can run while the open panel is still onscreen.
            panel?.orderOut(nil)
            DispatchQueue.main.async {
                guard let self else { return }
                guard response == .OK, let url, let rows = self.current else {
                    self.finish()
                    return
                }
                self.choice = TorrentLocationPlan(rows: rows, parent: url)
            }
        }
    }

    func confirm(moveData: Bool, verifiedOnly: Bool = false) {
        guard let choice, let current, choice.matches(current), !moveData || choice.canMove else { return }
        self.choice = nil
        if verifiedOnly && !moveData && choice.canCheckBatch {
            store?.send(.library(choice.choices.map(\.id), "drive-relink", choice.choices[0].parent.path))
        } else {
            store?.send(choice.action(moveData: moveData))
        }
    }

    func chooseAgain() {
        guard let choice, !choice.relinkOnly else { return }
        retry = choice.choices[0].parent.deletingLastPathComponent().path
        self.choice = nil
    }

    func didDismiss() {
        if let retry {
            self.retry = nil
            DispatchQueue.main.async { self.choose(at: retry) }
        } else {
            finish()
        }
    }

    private func finish() {
        targets = LibraryTargets([])
        store = nil
        retry = nil
        busy = false
    }
}

struct TorrentLocationButton: View {
    let store: GUIStore
    let torrent: Torrent
    @EnvironmentObject private var location: TorrentLocationFlow

    var body: some View {
        Button { location.start(torrent, in: store) } label: {
            Label(torrent.seedSource.isEmpty ? "Change Download Folder…" : "Locate Existing Files…",
                  systemImage: "folder.badge.gearshape")
        }
        .disabled(location.busy || torrent.changingLocation)
        .help(torrent.seedSource.isEmpty ? "Move the data or find files you already moved" :
            "Find and verify the original files after moving them in Finder")
    }
}

struct TorrentLocationSheet: View {
    let store: GUIStore
    let location: TorrentLocationFlow
    let choice: TorrentLocationPlan
    @SwiftUI.State private var verifiedOnly = true

    var body: some View {
        let _ = !store.libraryWindow.covered && store.fieldChanges.changed_torrents
        let first = choice.choices[0]
        let matches = choice.matches(store.state.torrents)
        let checked = choice.relinkOnly || (choice.canCheckBatch && verifiedOnly)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 26, weight: .medium)).symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(choice.includesOriginals || choice.relinkOnly ? "Locate Existing Files" : "Change Download Folder")
                        .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Text(choice.many ? "\(choice.choices.count) transfers" : first.torrent.name)
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        .help(choice.many ? "Review the destinations below." : first.torrent.name)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    destination(first)
                    if choice.duplicateDestination {
                        warning("Two transfers have the same destination. Move them separately to different folders.")
                    } else if !matches {
                        warning("The transfer changed. Choose the folder again.")
                    } else {
                        options(checked: checked)
                    }
                    if choice.many { destinations }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.vertical, 14)
            }
            Divider()
            HStack(spacing: 10) {
                if checked && !choice.includesOriginals && !choice.relinkOnly { moveButton(matches, primary: false) }
                Spacer(minLength: 0)
                Button("Cancel") { location.choice = nil }.keyboardShortcut(.cancelAction)
                Button(checked ? "Relink Verified Files" : "Use Existing Folder") {
                    location.confirm(moveData: false, verifiedOnly: verifiedOnly)
                }
                .keyboardShortcut(choice.includesOriginals || checked ? .defaultAction : nil)
                .disabled(!matches)
                if !checked && !choice.includesOriginals { moveButton(matches, primary: true) }
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .controlSize(.regular)
        .frame(minWidth: 410, idealWidth: 580, maxWidth: .infinity,
               minHeight: 280, idealHeight: choice.many ? 480 : 376, maxHeight: .infinity)
        .neutralInitialFocus()
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func moveButton(_ matches: Bool, primary: Bool) -> some View {
        Button("Move Data") { location.confirm(moveData: true) }
            .keyboardShortcut(primary ? .defaultAction : nil)
            .disabled(!choice.canMove || !matches)
    }

    private func destination(_ first: TorrentLocationChoice) -> some View {
        let folder = choice.many || first.destination == nil
        let path = folder ? first.parent.path : first.preview
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(folder ? "New parent folder" : "New location").font(.headline)
                Spacer()
                if !choice.relinkOnly {
                    Button("Choose Again…") { location.chooseAgain() }.controlSize(.small)
                }
            }
            Text(path).textSelection(.enabled).lineLimit(3).truncationMode(.middle).help(path)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !choice.many && choice.canMove {
                let current = first.torrent.downloadDir
                Text("Current folder  \(current)").font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(current)
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
    }

    private func warning(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func options(checked: Bool) -> some View {
        if !choice.relinkOnly {
            if choice.includesOriginals {
                Label("Originals are read-only. Move them in Finder, then choose the parent folder here.", systemImage: "lock")
            } else if choice.includesCurrentFolder {
                Text(choice.many ? "Some transfers already use this folder. Choose another folder to move all the files." :
                        "This is the current download folder. Choose another folder to move the files.")
            } else if choice.wouldNest {
                warning("This creates another folder with the same name. If the files are already here, choose the parent folder.")
            } else if !choice.canMove {
                Text("Move Data will be available once the torrent metadata is verified.")
            }
        }
        VStack(alignment: .leading, spacing: 8) {
            if choice.canMove {
                Text("Move Data").bold() + Text(" copies the files and removes the originals after verification.")
            }
            if checked {
                Text("Relink Verified Files").bold() + Text(" updates matching locations. A mismatch keeps the original location and pauses the transfer.")
            } else {
                Text("Use Existing Folder").bold() + Text(" checks the files here and leaves the originals untouched.")
            }
        }
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        if choice.canCheckBatch {
            Toggle("Require matching files before relinking each transfer", isOn: $verifiedOnly)
                .toggleStyle(.checkbox)
                .help("Keep the old location if files are missing or previously verified pieces have changed.")
        }
    }

    // Display the common parent once, so long folder names never hide the
    // individual destinations. Keep complete paths available for review.
    private var destinations: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            Text("Files and folders").font(.headline).padding(.bottom, 6)
            ForEach(choice.choices) { item in
                let resolved = item.destination
                let path = resolved ?? "\(item.torrent.name) — parent folder \(item.parent.path)"
                Divider()
                HStack(spacing: 6) {
                    Text(item.torrent.name).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled).help(path).accessibilityLabel(path)
                    if resolved == nil {
                        Spacer()
                        Text("Parent only").font(.caption).foregroundStyle(.secondary).fixedSize()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
            }
        }
    }
}
