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
    @ObservedObject var store: GUIStore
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
    @ObservedObject var store: GUIStore
    @StateObject private var panels = TorrentPanels()

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            folder("Incomplete", value: $store.state.incompleteDir)
            folder("Completed", value: $store.state.completedDir)
            Text(store.state.incompleteDir.isEmpty && store.state.completedDir.isEmpty
                 ? "New torrents use the default folder above. Choose a separate folder for downloads in progress or for finished files."
                 : "New torrents using the default folder move after the selected files are verified. Existing transfers, custom destinations and read-only seeds keep their folders.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .background(TorrentPanelAnchor(panels: panels).frame(width: 0, height: 0))
    }

    private func folder(_ label: String, value: Binding<String>) -> some View {
        let path = value.wrappedValue
        let fallback = store.state.downloadDir
        return HStack(spacing: 8) {
            Text(label).font(.system(size: 12, weight: .medium)).frame(width: 76, alignment: .leading)
            Text(path.isEmpty ? "Default folder" : path)
                .foregroundStyle(.secondary)
                .font(.system(size: 11, design: path.isEmpty ? .default : .monospaced))
                .lineLimit(1).truncationMode(.middle)
                .help(path.isEmpty ? fallback : path)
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

    init(torrent: Torrent, parent: URL) {
        self.torrent = torrent
        self.parent = parent
        // Compute once per choice. The worker also checks resolved paths and
        // drive identities, including symlinks the displayed paths can hide.
        sameFolder = (torrent.downloadDir as NSString).standardizingPath == parent.standardizedFileURL.path
    }

    var destination: String? {
        guard torrent.hasMetadata, !torrent.name.isEmpty, torrent.name != ".", torrent.name != "..",
              !torrent.name.contains("/") else { return nil }
        return parent.appendingPathComponent(torrent.name, isDirectory: false).path
    }

    var wouldNest: Bool {
        destination != nil && parent.lastPathComponent.localizedCaseInsensitiveCompare(torrent.name) == .orderedSame
    }

    var preview: String { destination ?? parent.path }
    var canMove: Bool {
        torrent.seedSource.isEmpty && !sameFolder && destination != nil && [40, 64].contains(torrent.infoHash.utf8.count)
    }

    func matches(_ row: Torrent) -> Bool {
        row.id == torrent.id && !row.changingLocation && row.downloadDir == torrent.downloadDir &&
            row.infoHash == torrent.infoHash && row.name == torrent.name && row.seedSource == torrent.seedSource
    }

    func action(moveData: Bool) -> GUIAction {
        .changeTorrentLocation(torrentId: torrent.id, path: parent.path, moveData: moveData)
    }
}

/// Every destination is reviewed before a single batch action reaches the
/// bridge. The worker applies its normal checks separately to each transfer.
struct TorrentLocationPlan: Identifiable {
    let choices: [TorrentLocationChoice]
    let duplicateDestination: Bool
    var id: Int { choices[0].id }
    var many: Bool { choices.count > 1 }
    var includesOriginals: Bool { choices.contains { !$0.torrent.seedSource.isEmpty } }
    var canMove: Bool { !duplicateDestination && choices.allSatisfy(\.canMove) }

    init(rows: [Torrent], parent: URL) {
        precondition(!rows.isEmpty)
        choices = rows.map { TorrentLocationChoice(torrent: $0, parent: parent) }
        // Match the engine's macOS reservation keys, including canonical
        // equivalents and case folds that change the number of characters.
        let paths = choices.compactMap { choice in
            choice.destination?.folding(options: .caseInsensitive, locale: nil)
        }
        duplicateDestination = Set(paths).count != paths.count
    }

    func matches(_ rows: [Torrent]) -> Bool {
        guard !duplicateDestination else { return false }
        if !many { return rows.contains(where: choices[0].matches) }
        let byID = Dictionary(uniqueKeysWithValues: choices.map { ($0.id, $0) })
        var matched = 0
        for row in rows {
            guard let choice = byID[row.id] else { continue }
            guard choice.matches(row) else { return false }
            matched += 1
            if matched == choices.count { return true }
        }
        return false
    }

    func action(moveData: Bool) -> GUIAction {
        if !many { return choices[0].action(moveData: moveData) }
        return .library(choices.map(\.id), moveData ? "move" : "locate", choices[0].parent.path)
    }
}

/// Query the actual host at presentation time. Neither the focused window
/// nor the key window is necessarily the library after dismissing a sheet.
struct TorrentLocationAnchor: NSViewRepresentable {
    let location: TorrentLocationFlow

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        location.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        location.anchor = view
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
    private var targets: Set<Int> = []
    private var retry: String?

    private var current: [Torrent]? {
        guard let rows = store?.state.torrents.filter({ targets.contains($0.id) && !$0.changingLocation }),
              !rows.isEmpty, rows.count == targets.count else { return nil }
        return rows
    }

    func start(_ torrent: Torrent, in store: GUIStore) {
        start([torrent], in: store)
    }

    func start(_ rows: [Torrent], in store: GUIStore) {
        guard !busy, let torrent = rows.first, !rows.contains(where: \.changingLocation) else { return }
        busy = true
        self.store = store
        targets = Set(rows.map(\.id))
        // Let AppKit end menu tracking before attaching a document sheet.
        DispatchQueue.main.async { self.choose(at: torrent.downloadDir) }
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

    func confirm(moveData: Bool) {
        guard let choice, let current, choice.matches(current), !moveData || choice.canMove else { return }
        self.choice = nil
        store?.send(choice.action(moveData: moveData))
    }

    func chooseAgain() {
        guard let choice else { return }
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
        targets = []
        store = nil
        retry = nil
        busy = false
    }
}

struct TorrentLocationButton: View {
    @ObservedObject var store: GUIStore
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
    @ObservedObject var store: GUIStore
    let location: TorrentLocationFlow
    let choice: TorrentLocationPlan

    var body: some View {
        let first = choice.choices[0]
        let matches = choice.matches(store.state.torrents)
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 28)).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(choice.includesOriginals ? "Locate Existing Files" : "Change Download Folder").font(.headline)
                    Text(choice.many ? "\(choice.choices.count) transfers" : first.torrent.name)
                        .lineLimit(2).truncationMode(.middle).foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                if choice.many {
                    Text("New locations").font(.subheadline.weight(.semibold))
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(choice.choices) { item in
                                let path = item.destination ?? "\(item.torrent.name) — parent folder \(item.preview)"
                                Text(path).textSelection(.enabled).lineLimit(2).truncationMode(.middle).help(path)
                            }
                        }
                    }.frame(height: 100)
                } else {
                    Text(first.destination == nil ? "New parent folder" : "New location")
                        .font(.subheadline.weight(.semibold))
                    Text(first.preview)
                        .textSelection(.enabled).lineLimit(4).truncationMode(.middle).help(first.preview)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))

            if choice.duplicateDestination {
                Label("Two transfers have the same destination. Move them separately to different folders.", systemImage: "exclamationmark.triangle")
            } else if !matches {
                Label("The transfer changed. Choose the folder again.", systemImage: "exclamationmark.triangle")
            } else if choice.includesOriginals {
                Label("Originals are read-only. Move them in Finder, then choose the parent folder here.", systemImage: "lock")
            } else if choice.choices.contains(where: \.sameFolder) {
                Text(choice.many ? "Some transfers already use this folder. Choose another folder to move all the files." :
                        "This is the current download folder. Choose another folder to move the files.")
            } else if choice.choices.contains(where: \.wouldNest) {
                Label("This creates another folder with the same name. If the files are already here, choose the parent folder.", systemImage: "exclamationmark.triangle")
            } else if !choice.canMove {
                Text("Move Data will be available once the torrent metadata is verified.")
            }
            VStack(alignment: .leading, spacing: 8) {
                if choice.canMove {
                    let source = choice.many ? "their current folders" : "“\(first.torrent.downloadDir)”"
                    (Text("Move Data").bold() + Text(" copies the files from \(source) and removes the originals after verification."))
                        .lineLimit(4).truncationMode(.middle).help(source)
                }
                Text("Use Existing Folder").bold() + Text(" checks the files here and leaves the originals untouched.")
            }
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button("Choose Again…") { location.chooseAgain() }
                Spacer()
                Button("Cancel") { location.choice = nil }.keyboardShortcut(.cancelAction)
                Button("Use Existing Folder") { location.confirm(moveData: false) }
                    .keyboardShortcut(choice.includesOriginals ? .defaultAction : nil)
                    .disabled(!matches)
                if !choice.includesOriginals {
                    Button("Move Data") { location.confirm(moveData: true) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!choice.canMove || !matches)
                }
            }
        }
        .padding(22)
        .frame(width: 580, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
