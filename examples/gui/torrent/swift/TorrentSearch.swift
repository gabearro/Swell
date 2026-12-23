import AppKit
import SwiftUI
import UniformTypeIdentifiers

private typealias SearchState = SwiftUI.State

/// A provider is an HTTPS RSS or Atom URL, optionally with one query value
/// replaced on submit. Don't send keystrokes or search history anywhere.
enum TorrentSearch {
    struct Problem: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
        init(_ text: String) { detail = text }
    }

    struct Match: Identifiable, Sendable {
        let id: String
        let title: String
        let detail: String
        var libraryID: Int?
        var item: TorrentFeed.Item?
        var file: URL?

        init(row: Torrent) {
            id = "library-\(row.id)"
            title = row.name
            detail = [row.state.capitalized, formatBytes(row.totalSize), row.tags]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            libraryID = row.id
        }

        init(file url: URL) {
            id = url.absoluteString
            title = url.deletingPathExtension().lastPathComponent
            detail = url.deletingLastPathComponent().path
            file = url
        }

        init(item: TorrentFeed.Item) {
            id = item.identity
            title = item.title.isEmpty ? "Untitled torrent" : item.title
            var fields = [item.magnet ? "Magnet" : URL(string: item.address)?.host ?? "Torrent file"]
            if let bytes = item.size { fields.append(formatBytes(Double(bytes))) }
            if let seeds = item.seeders { fields.append("\(seeds) seeds") }
            if let leeches = item.leechers { fields.append("\(leeches) downloaders") }
            detail = fields.joined(separator: " · ")
            self.item = item
        }
    }

    static func providerURL(_ template: String, query: String) throws -> URL {
        let value = template.trimmingCharacters(in: .whitespacesAndNewlines)
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term.utf8.count <= 512 else { throw Problem("Enter a shorter search term.") }
        guard value.utf8.count <= 8192 else { throw Problem("The provider URL is too long.") }
        let components = value.components(separatedBy: "{query}")
        if components.count > 1 {
            guard components.count == 2, components[0].contains("?"), components[0].hasSuffix("="),
                  let query = term.addingPercentEncoding(withAllowedCharacters: CharacterSet(
                    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")),
                  let url = TorrentFeed.https(components.joined(separator: query)) else {
                throw Problem("Use {query} once, as the value of an HTTPS query parameter.")
            }
            return url
        }
        guard let url = TorrentFeed.https(value) else {
            throw Problem("Choose an HTTPS RSS, Atom or Torznab search URL.")
        }
        return url
    }

    static func matcher(_ term: String) -> @Sendable (String) -> Bool {
        let words = term.split(whereSeparator: \.isWhitespace).map(String.init)
        return { value in words.allSatisfy { value.localizedStandardContains($0) } }
    }

    static func inLibrary(_ rows: [Torrent], query: String) -> [Match] {
        // A short word can occur in an unrelated tag or even the info hash.
        // Keep library order within each rank. Limit results after ranking so
        // an exact match beyond the first thousand rows can still be selected.
        let needle = query.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !needle.isEmpty else { return [] }
        let matches = matcher(needle)
        let limit = 1000
        var ranks = Array(repeating: [Int](), count: 5)
        for index in rows.indices {
            if Task.isCancelled { return [] }
            let row = rows[index]
            let rank: Int
            if row.infoHash.caseInsensitiveCompare(needle) == .orderedSame {
                rank = 0
            } else if let range = row.name.localizedStandardRange(of: needle) {
                if range.lowerBound != row.name.startIndex { rank = 2 }
                else { rank = range.upperBound == row.name.endIndex ? 0 : 1 }
            } else if matches(row.name) {
                rank = 3
            } else if ranks[4].count < limit &&
                        matches([row.name, row.tags, row.infoHash, row.trackerHosts].joined(separator: " ")) {
                rank = 4
            } else {
                continue
            }
            if ranks[rank].count < limit { ranks[rank].append(index) }
            if ranks[0].count == limit { break }
        }
        return ranks.joined().prefix(limit).map { Match(row: rows[$0]) }
    }

    static func inFolder(_ folder: URL, query: String) throws -> [Match] {
        let matches = matcher(query)
        guard let entries = FileManager.default.enumerator(at: folder,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants, .skipsPackageDescendants]) else {
            throw Problem("Couldn’t open the selected folder.")
        }
        var found: [Match] = []
        for case let file as URL in entries {
            try Task.checkCancellation()
            guard file.pathExtension.lowercased() == "torrent", matches(file.lastPathComponent),
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            found.append(Match(file: file))
            if found.count == 1000 { break }
        }
        return found.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    static func results(_ data: Data, base: URL, localTerm: String?) throws -> [Match] {
        try TorrentFeed.parse(data, base: base, matches: localTerm.map(matcher)).map(Match.init(item:))
    }

    static func online(_ template: String, query: String) async throws -> [Match] {
        let url = try providerURL(template, query: query)
        let (data, response) = try await FeedRequest.fetch(url, limit: TorrentFeed.feedLimit)
        try Task.checkCancellation()
        return try results(data, base: response.url ?? url,
                           localTerm: template.contains("{query}") ? nil : query)
    }

    static func review(_ match: Match, cache: URL) async throws -> URL {
        if let file = match.file { return file }
        guard let item = match.item else { throw Problem("Choose a result first.") }
        if item.magnet, let url = URL(string: item.address) { return url }
        guard let url = TorrentFeed.https(item.address) else { throw Problem("Invalid download link.") }
        let (data, _) = try await FeedRequest.fetch(url, limit: TorrentFeed.torrentLimit)
        try Task.checkCancellation()
        var scan = SourceScan(history: SourceHistory())
        try scan.prepare(data, identity: item.identity, cache: cache)
        guard let result = scan.downloads.first else { throw Problem("Couldn’t prepare this torrent.") }
        return URL(fileURLWithPath: result.address)
    }
}

struct TorrentSearchButton: View {
    let store: GUIStore
    let isDark: Bool
    @SearchState private var showing = false
    @SearchState private var selection: URL?
    @SearchState private var provider = ""

    var body: some View {
        Button {
            showing = true
        } label: {
            Component_ToolbarIconButton(store: store, icon: "magnifyingglass",
                                        helpText: "Search torrents", isDark: isDark)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Search torrents")
        .keyboardShortcut("f", modifiers: [.command, .shift])
        .sheet(isPresented: $showing, onDismiss: reviewSelection) {
            TorrentSearchPanel(store: store, provider: $provider, feeds: TorrentSources.shared.sources.filter {
                $0.kind == .feed
            }) { url in
                selection = url
                showing = false
            }
        }
    }

    private func reviewSelection() {
        guard let selected = selection else { return }
        selection = nil
        let queue = TorrentOpenQueue()
        queue.enqueue(selected)
        queue.presentNext(in: store)
    }
}

private struct TorrentSearchPanel: View {
    enum Scope: Hashable { case dht, library, folder, provider, feed(UUID) }
    enum Ordering: String, CaseIterable {
        case relevance = "Source Order", seeds = "Most Seeds", size = "Largest First", name = "Name"
    }
    let store: GUIStore
    @Binding var provider: String
    let feeds: [TorrentSource]
    let review: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    @SearchState private var query = ""
    @SearchState private var scope = Scope.dht
    @SearchState private var folder: URL?
    @SearchState private var results: [TorrentSearch.Match] = []
    @SearchState private var selection: String?
    @SearchState private var issue: String?
    @SearchState private var busy = false
    @SearchState private var submitted = false
    @SearchState private var order = Ordering.relevance
    @SearchState private var work: Task<Void, Never>?
    @SearchState private var ticket = UUID()
    private var selected: TorrentSearch.Match? { results.first { $0.id == selection } }
    private var remote: Bool { scope != .library && scope != .folder }
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Search Torrents").font(.title2.bold())
                Spacer()
                Picker("Search in", selection: $scope) {
                    Text("DHT Index").tag(Scope.dht)
                    Text("Library").tag(Scope.library)
                    Text("Torrent Folder").tag(Scope.folder)
                    if !feeds.isEmpty {
                        Divider()
                        ForEach(feeds) { feed in Text(feed.title).tag(Scope.feed(feed.id)) }
                    }
                    Divider()
                    Text("HTTPS Provider").tag(Scope.provider)
                }
                .fixedSize()
            }
            if scope == .dht {
                DhtSearchPane(store: store, review: review)
            } else {
                otherSources
            }
        }
        .padding(20)
        .frame(width: 612, height: 502)
        .onAppear { editing = scope != .dht }
        .onChange(of: scope) { reset(); editing = scope != .dht }
        .onDisappear { cancel() }
    }

    @ViewBuilder private var otherSources: some View {
        Group {
            if scope == .provider {
                TextField("https://example.org/search?t=search&q={query}", text: $provider)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: provider) { reset() }
                Text("Use an RSS, Atom or Torznab address. Add {query} to send a search term. The address stays in memory until you quit.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if scope == .folder {
                HStack {
                    Text(folder?.path ?? "Choose a folder of .torrent files")
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…", action: choose)
                }
            }
            HStack {
                TextField(scope == .library ? "Name, tag, hash or tracker" : "Search by title", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($editing)
                    .onSubmit(search)
                    .onChange(of: query) { reset() }
                Button("Search", action: search)
                    .disabled(term.isEmpty || busy || (scope == .folder && folder == nil))
                    .keyboardShortcut(.return, modifiers: [.command])
            }
            if remote {
                Text("HTTPS requests use the Mac’s network settings. Choose Review to fetch a torrent file.")
                    .foregroundStyle(.secondary).font(.caption)
            }
            resultList
            HStack {
                if busy { ProgressView().controlSize(.small) }
                if let issue {
                    Text(issue).foregroundStyle(.red).lineLimit(2).help(issue)
                } else if submitted && !busy {
                    Text("\(results.count)\(results.count == 1000 ? "+" : "") results").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(scope == .library ? "Show Torrent" : "Review…", action: accept)
                    .disabled(busy || selected == nil)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    @ViewBuilder private var resultList: some View {
        if results.isEmpty {
            ContentUnavailableView {
                Label(submitted && !busy ? "No Matches" : "Find a Torrent", systemImage: "magnifyingglass")
            } description: {
                Text(busy ? "Searching…" : submitted ? "Try a different title or source." :
                    "Search your library, a local folder or a feed. Nothing starts downloading until you confirm.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack {
                Text("Results").font(.headline)
                Spacer()
                if remote {
                    Picker("Order", selection: $order) {
                        ForEach(Ordering.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().fixedSize().controlSize(.small)
                }
            }
            List(sorted, selection: $selection) { match in
                HStack(spacing: 10) {
                    Image(systemName: match.libraryID != nil ? "tray" : match.item?.magnet == true ? "link" : "doc")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: match.title).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: match.detail).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 3)
                .contentShape(Rectangle())
                .tag(match.id)
                .help(match.title)
            }
            .listStyle(.bordered)
        }
    }

    private var sorted: [TorrentSearch.Match] {
        guard remote else { return results }
        switch order {
        case .relevance: return results
        case .seeds: return results.sorted { ($0.item?.seeders ?? -1) > ($1.item?.seeders ?? -1) }
        case .size: return results.sorted { ($0.item?.size ?? -1) > ($1.item?.size ?? -1) }
        case .name: return results.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }

    private func choose() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        picker.prompt = "Search Here"
        picker.begin { response in
            if response == .OK, let url = picker.url { reset(); folder = url }
        }
    }

    private func cancel() {
        work?.cancel()
        work = nil
        busy = false
        ticket = UUID()
    }

    private func reset() {
        cancel()
        issue = nil
        results.removeAll()
        selection = nil
        submitted = false
    }

    private func search() {
        guard !term.isEmpty, term.utf8.count <= 512, !busy else { return }
        reset()
        let current = ticket
        let needle = term
        let target = scope
        let rows = scope == .library ? store.state.torrents : []
        let address: String
        if case .feed(let id) = target { address = feeds.first { $0.id == id }?.location ?? "" }
        else { address = provider }
        let folderURL = folder
        busy = true
        submitted = true
        work = Task {
            let job = Task.detached(priority: .userInitiated) { () throws -> [TorrentSearch.Match] in
                switch target {
                case .dht: return []
                case .library: return TorrentSearch.inLibrary(rows, query: needle)
                case .folder:
                    guard let folderURL else { throw TorrentSearch.Problem("Choose a folder.") }
                    return try TorrentSearch.inFolder(folderURL, query: needle)
                case .provider, .feed: return try await TorrentSearch.online(address, query: needle)
                }
            }
            do {
                let found = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                guard current == ticket, !Task.isCancelled else { return }
                results = found
                selection = found.first?.id
            } catch {
                guard current == ticket, !Task.isCancelled else { return }
                issue = error.localizedDescription
            }
            busy = false
        }
    }

    private func accept() {
        guard let selected, !busy else { return }
        if let id = selected.libraryID {
            guard store.state.torrents.contains(where: { $0.id == id }) else {
                issue = "This torrent has been removed."
                return
            }
            store.send(.selectTorrent(torrentId: id))
            dismiss()
            return
        }
        busy = true
        issue = nil
        let current = ticket
        work = Task {
            let job = Task.detached(priority: .userInitiated) {
                try await TorrentSearch.review(selected, cache: URL.applicationSupportDirectory
                    .appendingPathComponent("CpsTorrent/Sources", isDirectory: true))
            }
            do {
                let url = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                guard current == ticket, !Task.isCancelled else { return }
                busy = false
                review(url)
            } catch {
                guard current == ticket, !Task.isCancelled else { return }
                busy = false
                issue = error.localizedDescription
            }
        }
    }
}
