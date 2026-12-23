import SwiftUI

private typealias FileState = SwiftUI.State

/// A path is immutable for a given torrent and metainfo index. Cache just
/// the matching offsets so changes to live progress cannot make rows stale.
@MainActor
final class FileSearchIndex: ObservableObject {
    @Published var query = ""
    private var term = ""
    private var total = 0
    private var offsets: [Int] = []

    func rows(_ files: [TorrentFile]) -> [TorrentFile] {
        let next = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty else { return files }
        if next != term || files.count != total {
            term = next
            total = files.count
            offsets = files.indices.filter { files[$0].path.localizedCaseInsensitiveContains(next) }
        }
        return offsets.map { files[$0] }
    }
}

struct TorrentFiles: View, Equatable {
    let store: GUIStore
    let isDark: Bool
    let files: [TorrentFile]
    let transferID: Int
    let torrent: Torrent?
    @StateObject private var search = FileSearchIndex()
    @FileState private var preview: VerifiedMedia?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        // Include every input to the priority controls and media eligibility.
        // Playback itself subscribes to live updates while the sheet is open.
        lhs.store === rhs.store && lhs.isDark == rhs.isDark && lhs.transferID == rhs.transferID &&
            lhs.torrent?.state == rhs.torrent?.state && lhs.torrent?.seedSource == rhs.torrent?.seedSource &&
            lhs.torrent?.hasMetadata == rhs.torrent?.hasMetadata &&
            lhs.torrent?.openingSource == rhs.torrent?.openingSource &&
            LibraryIndex.sharesStorage(lhs.files, rhs.files)
    }

    var body: some View {
        let moving = torrent?.changingLocation ?? false
        let readOnly = !(torrent?.seedSource ?? "").isEmpty
        let updating = ["downloading", "checking", "seeding", "selected", "idle"].contains(torrent?.state ?? "")
        let rows = search.rows(files)
        let selected = files.reduce(0) { $0 + ($1.priority == "skip" ? 0 : 1) }
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                if files.count > 1 {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search files", text: $search.query)
                            .textFieldStyle(.plain)
                            .accessibilityLabel("Search files")
                        if !search.query.isEmpty {
                            Button { search.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Clear file search")
                        }
                    }
                    .padding(7)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                    Text(readOnly ? "\(files.count) files · Read-only" : "\(selected) of \(files.count) selected")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    if !readOnly {
                        Menu("All Files") {
                            Button("Download All Files") { store.send(.setAllFilePriorities(priority: "normal")) }
                            Button("Download All Sequentially") { store.send(.setAllFilePriorities(priority: "sequential")) }
                            Button("Skip All Files") { store.send(.setAllFilePriorities(priority: "skip")) }
                        }
                        .fixedSize()
                        .controlSize(.small)
                        .disabled(moving)
                        .help("Change all files, including those outside the search results")
                    }
                } else {
                    Text(readOnly ? "1 file · Read-only" : "1 file")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
            if rows.isEmpty {
                ContentUnavailableView.search(text: search.query)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows, id: \.index) { file in
                            VStack(spacing: 0) {
                                HStack(spacing: 0) {
                                    Component_FileRow(store: store, file: file, isDark: isDark,
                                                      readOnly: readOnly, updating: updating, multiple: files.count > 1)
                                        .disabled(moving)
                                    if VerifiedMedia.supported(file) {
                                        let issue = VerifiedMedia.unavailableReason(torrent, file)
                                        Button {
                                            guard let media = VerifiedMedia(id: transferID, file: file) else { return }
                                            var index = -1
                                            if media.unavailableReason(in: store.state, row: &index) == nil {
                                                preview = media
                                            }
                                        } label: {
                                            Image(systemName: "play.circle").font(.system(size: 17))
                                        }
                                        .buttonStyle(.plain)
                                        .foregroundStyle(issue == nil ? Color.accentColor : Color.secondary.opacity(0.65))
                                        .disabled(issue != nil)
                                        .padding(.trailing, 12)
                                        .accessibilityLabel("Play \(file.path)")
                                        .help(issue ?? "Play verified pieces")
                                        .accessibilityHint(issue ?? "Play verified pieces")
                                    }
                                }
                                if file.index != rows.last?.index {
                                    Divider().padding(.horizontal, 14)
                                }
                            }
                        }
                    }
                    .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .padding(20)
        .sheet(item: $preview) { media in
            TorrentPlaybackSheet(store: store, media: media)
        }
    }
}
