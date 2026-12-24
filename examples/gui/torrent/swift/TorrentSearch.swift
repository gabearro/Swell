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
            if let seeds = item.seeders { fields.append(seeds == 1 ? "1 seed" : "\(seeds.formatted()) seeds") }
            if let leeches = item.leechers { fields.append(leeches == 1 ? "1 downloader" : "\(leeches.formatted()) downloaders") }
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

/// Keep the sheet and the in-memory provider on the window, so replacing
/// toolbar items doesn't discard an open search or its pending review.
struct TorrentSearchPresentation: ViewModifier {
    let store: GUIStore
    @Binding var isPresented: Bool
    @SearchState private var provider = ""
    @SearchState private var selection: URL?

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented, onDismiss: reviewSelection) {
            TorrentSearchPanel(store: store, provider: $provider, feeds: TorrentSources.shared.sources.filter {
                $0.kind == .feed
            }) { url in
                selection = url
                isPresented = false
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

/// Keep native search editing and clearing inside the sheet. Only an explicit
/// Return submits a remote search. Ending editing or clearing cannot submit.
struct TorrentQueryField: NSViewRepresentable {
    let prompt: String
    @Binding var text: String
    let submit: () -> Void
    let focusResults: () -> Bool
    var takesFocus = true

    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        var owner: TorrentQueryField
        init(_ owner: TorrentQueryField) { self.owner = owner }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            owner.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if command == #selector(NSResponder.insertNewline(_:)) {
                owner.submit()
                return true
            }
            if command == #selector(NSResponder.moveDown(_:)) { return owner.focusResults() }
            return false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        field.maximumRecents = 0
        field.recentsAutosaveName = nil
        field.sendsWholeSearchString = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        guard takesFocus else { return field }
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.owner = self
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
        if field.stringValue != text { field.stringValue = text }
    }
}

struct TorrentSearchRow: View {
    let icon: String
    let title: String
    let detail: String
    var indexed: Date?

    var body: some View {
        HStack(spacing: 10) {
            if icon == "doc" || icon == "folder" {
                let artwork = icon == "folder" ? TransferArtwork.folder : .init(name: title)
                Image(nsImage: artwork.image).resizable().scaledToFit()
                    .frame(width: 30, height: 30).accessibilityHidden(true)
            } else {
                Image(systemName: icon)
                    .font(.title2).foregroundStyle(Color.accentColor)
                    .frame(width: 30, height: 30).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).font(.body.weight(.medium))
                    .lineLimit(1).truncationMode(.middle)
                if !detail.isEmpty {
                    Text(verbatim: detail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if let indexed {
                Text(indexed, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                    .font(.callout).foregroundStyle(.secondary).fixedSize()
                    .accessibilityLabel("Indexed \(indexed.formatted(date: .abbreviated, time: .shortened))")
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct TorrentDiscoveryIssue: View {
    let message: String

    var body: some View {
        Label {
            Text(verbatim: message).lineLimit(2)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .font(.callout)
        .help(message)
        .accessibilityLabel("Error. \(message)")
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
    @StateObject private var panels = TorrentPanels()
    @FocusState private var resultsFocused: Bool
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
    private var primaryTitle: String { scope == .library ? "Show Torrent" : "Review…" }
    private var canSearch: Bool {
        !term.isEmpty && term.utf8.count <= 512 && !busy && (scope != .folder || folder != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Text("Search Torrents").font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("Search in", selection: $scope) {
                    Text("DHT Index").tag(Scope.dht)
                    Text("Library").tag(Scope.library)
                    Text("Torrent Folder").tag(Scope.folder)
                    if !feeds.isEmpty {
                        Divider()
                        ForEach(feeds) { feed in Text(verbatim: feed.title).tag(Scope.feed(feed.id)) }
                    }
                    Divider()
                    Text("HTTPS Provider").tag(Scope.provider)
                }
                .frame(width: 254, alignment: .trailing)
            }
            if scope == .dht {
                DhtSearchPane(store: store, review: review)
            } else {
                otherSources
            }
        }
        .padding(20)
        .frame(width: 640, height: 536)
        .background(TorrentPanelAnchor(panels: panels).frame(width: 0, height: 0))
        .onChange(of: scope) { _, _ in queryChanged() }
        .onDisappear { cancel() }
    }

    private var otherSources: some View {
        VStack(alignment: .leading, spacing: 12) {
            if scope == .provider {
                VStack(alignment: .leading, spacing: 5) {
                    TextField("https://example.org/search?q={query}", text: $provider)
                        .accessibilityLabel("HTTPS provider URL")
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .onChange(of: provider) { reset() }
                    Text("RSS, Atom or Torznab. Add {query} to send the term. The URL stays in memory until you quit.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else if scope == .folder {
                HStack {
                    Label(folder?.path ?? "Choose a folder of .torrent files", systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle)
                        .help(folder?.path ?? "Choose a torrent folder")
                    Spacer()
                    Button("Choose…", action: choose).accessibilityLabel("Choose torrent folder")
                }
            }
            HStack(spacing: 8) {
                TorrentQueryField(prompt: scope == .library ? "Name, tag, hash or tracker" : "Search by title",
                                  text: $query, submit: search) {
                    guard !results.isEmpty else { return false }
                    resultsFocused = true
                    return true
                }
                .id(scope)
                .onChange(of: query) { queryChanged() }
                Button("Search", action: search)
                    .disabled(!canSearch)
                    .keyboardShortcut(.return, modifiers: [.command])
            }
            if remote {
                HStack(spacing: 10) {
                    Text("HTTPS uses your Mac’s network settings. Review fetches the torrent file.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Picker("Sort results by", selection: $order) {
                        ForEach(Ordering.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().fixedSize().controlSize(.small)
                }
            }
            resultList.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 10) {
                if busy {
                    ProgressView().controlSize(.small)
                    Text(scope == .library || results.isEmpty ? "Searching…" : "Preparing review…")
                        .foregroundStyle(.secondary)
                } else if let issue {
                    TorrentDiscoveryIssue(message: issue)
                } else if submitted {
                    Text(results.count == 1000 ? "1,000+ results" :
                         results.count == 1 ? "1 result" : "\(results.count.formatted()) results")
                        .foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer(minLength: 4)
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(primaryTitle, action: accept)
                    .disabled(busy || selected == nil)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    @ViewBuilder private var resultList: some View {
        if results.isEmpty {
            if !busy && issue == nil {
                if submitted {
                    ContentUnavailableView.search(text: term)
                } else {
                    ContentUnavailableView("Find a Torrent", systemImage: "magnifyingglass",
                        description: Text(scope == .library ? "Search by name, tag, info hash or tracker." :
                            scope == .folder ? "Choose a folder, then search its torrent files by name." :
                            "Choose Search to request results. You can review each torrent before adding it."))
                }
            } else if !busy {
                ContentUnavailableView("Search Unavailable", systemImage: "magnifyingglass",
                                       description: Text("Check the source and try again."))
            } else {
                Color.clear
            }
        } else {
            List(sorted, selection: $selection) { match in
                TorrentSearchRow(icon: match.libraryID != nil ? "tray" : match.item?.magnet == true ? "link" : "doc",
                                 title: match.title, detail: match.file == nil ? match.detail : "")
                    .tag(match.id)
                    .help(match.file?.path ?? match.title)
            }
            .listStyle(.bordered)
            .focused($resultsFocused)
            .accessibilityLabel("Search results")
            .contextMenu(forSelectionType: String.self) { ids in
                if let id = ids.first { Button(primaryTitle) { open(id) }.disabled(busy) }
            } primaryAction: { ids in
                if let id = ids.first { open(id) }
            }
            .onKeyPress(.return) { accept(); return .handled }
        }
    }

    private func open(_ id: String) {
        guard !busy, let match = results.first(where: { $0.id == id }) else { return }
        selection = id
        accept(match)
    }

    private func queryChanged() {
        // Never send a keystroke or scan a folder on a source change.
        let tooLong = term.utf8.count > 512
        if scope == .library, !term.isEmpty, !tooLong {
            startSearch(typing: true)
        } else {
            reset()
            if tooLong { issue = "Enter a shorter search term." }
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
        panels.present(picker) { url in
            reset()
            folder = url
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
        guard canSearch else { return }
        startSearch(typing: false)
    }

    private func startSearch(typing: Bool) {
        // Hold the existing library rows in place until their replacements
        // arrive. Actions stay disabled while the displayed results are stale.
        if scope == .library, results.first?.libraryID != nil {
            cancel()
            issue = nil
        } else {
            reset()
        }
        let current = ticket
        let needle = term
        let target = scope
        let address: String
        if case .feed(let id) = target { address = feeds.first { $0.id == id }?.location ?? "" }
        else { address = provider }
        let folderURL = folder
        busy = true
        submitted = true
        work = Task {
            if typing {
                do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            }
            guard current == ticket, !Task.isCancelled else { return }
            let rows = target == .library ? store.state.torrents : []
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
        if let selected { accept(selected) }
    }

    private func accept(_ selected: TorrentSearch.Match) {
        guard !busy else { return }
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
