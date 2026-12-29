import AppKit
import SwiftUI
import UniformTypeIdentifiers

private typealias SearchState = SwiftUI.State

/// A provider is an HTTPS RSS or Atom URL, optionally with one query value
/// replaced on submit. Don't send keystrokes or search history anywhere.
enum TorrentSearch {
    enum Ordering: String, CaseIterable {
        case relevance = "Source Order", seeds = "Most Seeds", downloadability = "Downloadability"
        case recent = "Newest Published", size = "Largest First", name = "Name"
    }

    /// Only changes to the chosen source can retire a request. In
    /// particular, don't copy a provider URL into other searches.
    struct Query: Equatable, Sendable {
        let source: DiscoverySource
        let term: String
        let address: String
        let folder: URL?
        let version: UInt64

        init(_ source: DiscoverySource, term: String, address: String = "",
             folder: URL? = nil, version: UInt64 = 0) {
            self.source = source
            self.term = source == .dht ? "" : term
            switch source {
            case .provider, .feed: self.address = address
            default: self.address = ""
            }
            self.folder = source == .folder ? folder : nil
            self.version = source == .library ? version : 0
        }
    }

    struct Request: Equatable, Sendable {
        let query: Query
        let id = UUID()

        func accepts(_ active: Self?, current: Query, visible: Bool) -> Bool {
            visible && active?.id == id && query == current
        }
    }

    struct Problem: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
        init(_ text: String) { detail = text }
    }

    struct Match: Identifiable, Sendable {
        let id: String
        let title: String
        let detail: String
        private var library: LibraryTransferIdentity?
        private var offset: Int?
        private var libraryState: String?
        private var librarySize: Double?
        var libraryID: Int? { library?.id }
        var item: TorrentFeed.Item?
        var file: URL?
        private var stamp: TorrentCreation.Stamp?

        init(row: Torrent, offset: Int? = nil) {
            id = "library-\(row.id)"
            title = row.name
            detail = Self.summary(row)
            library = LibraryTransferIdentity(row)
            libraryState = row.state
            librarySize = row.totalSize
            self.offset = offset
        }

        private static func summary(_ row: Torrent) -> String {
            [row.state.capitalized, formatBytes(row.totalSize), row.tags]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }

        func summary(in rows: [Torrent]) -> String {
            guard let offset, rows.indices.contains(offset),
                  rows[offset].state != libraryState || rows[offset].totalSize != librarySize,
                  belongs(to: rows[offset]) else { return detail }
            return Self.summary(rows[offset])
        }

        func belongs(to row: Torrent) -> Bool { library == LibraryTransferIdentity(row) }

        func belongs(in rows: [Torrent]) -> Bool {
            guard let offset, rows.indices.contains(offset) else { return false }
            return belongs(to: rows[offset])
        }

        func sameTransfer(as match: Self) -> Bool { library != nil && library == match.library }

        init(file url: URL, stamp: TorrentCreation.Stamp) {
            id = url.absoluteString
            title = url.deletingPathExtension().lastPathComponent
            detail = url.deletingLastPathComponent().path
            file = url
            self.stamp = stamp
        }

        func unchangedFile() -> Bool {
            guard let file, let stamp else { return false }
            return (try? SourceScan.fileStamp(file)) == stamp
        }

        init(item: TorrentFeed.Item) {
            id = item.identity
            title = item.title.isEmpty ? "Untitled torrent" : item.title
            var fields = [item.magnet ? "Magnet" : URL(string: item.address)?.host ?? "Torrent file"]
            if let bytes = item.size { fields.append(formatBytes(Double(bytes))) }
            if let seeds = item.seeders { fields.append(seeds == 1 ? "1 seed" : "\(seeds.formatted()) seeds") }
            if let leeches = item.leechers { fields.append(leeches == 1 ? "1 downloader" : "\(leeches.formatted()) downloaders") }
            if item.copies > 1 { fields.append("\(item.copies) listings") }
            detail = fields.joined(separator: " · ")
            self.item = item
        }

        var downloadability: Double {
            guard let seeders = item?.seeders else { return -1 }
            let seeds = Double(seeders)
            // A relative ordering hint. Provider counts are self-reported.
            let demand = Double(item?.leechers ?? 0)
            return seeds * (1 + min(seeds, 20)) / (1 + seeds + demand)
        }
    }

    /// Sort and group a feed once per order, outside SwiftUI's body. Keep
    /// provider order so changing the picker never reissues a web request.
    struct Page: Sendable {
        let source, matches: [Match]
        let groups: [DiscoveryGroup<Match>]
        let order: Ordering
        private let offsets: [String: Int]

        init(_ rows: [Match] = [], order: Ordering? = nil) {
            self.order = order ?? .relevance
            source = order == nil ? [] : rows
            switch self.order {
            case .relevance: matches = rows
            case .seeds: matches = rows.sorted { ($0.item?.seeders ?? -1) > ($1.item?.seeders ?? -1) }
            case .downloadability: matches = rows.sorted { $0.downloadability > $1.downloadability }
            case .recent: matches = rows.sorted { ($0.item?.published ?? .distantPast) > ($1.item?.published ?? .distantPast) }
            case .size: matches = rows.sorted { ($0.item?.size ?? -1) > ($1.item?.size ?? -1) }
            case .name: matches = rows.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            }
            var index = [String: Int]()
            for i in matches.indices { index[matches[i].id] = i }
            offsets = index
            groups = order == nil ? [] : DiscoveryGroup.grouped(matches, title: \.title, size: { $0.item?.size })
        }

        func match(_ id: String?) -> Match? {
            guard let id, let index = offsets[id] else { return nil }
            return matches[index]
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

    /// Word matches may span a name, tag, hash and tracker. Reuse the
    /// title search when ranking a single word, and only inspect metadata
    /// for missing words. Alert scans use the same matching rules.
    struct LibraryQuery {
        let needle: String
        let words: [String]

        init(_ query: String) {
            words = query.split(whereSeparator: \.isWhitespace).map(String.init)
            needle = words.joined(separator: " ")
        }

        func wordRank(_ row: Torrent, missedPhrase: Bool = false, includeMetadata: Bool = true) -> Int? {
            guard !words.isEmpty else { return nil }
            var other: String?
            for word in words {
                if (!missedPhrase || words.count > 1) && row.name.localizedStandardContains(word) { continue }
                guard includeMetadata else { return nil }
                if other == nil { other = [row.tags, row.infoHash, row.trackerHosts].joined(separator: " ") }
                guard other?.localizedStandardContains(word) == true else { return nil }
            }
            return other == nil ? 3 : 4
        }
    }

    static func inLibrary(_ rows: [Torrent], query: String) -> [Match] {
        // A short word can occur in an unrelated tag or even the info hash.
        // Keep library order within each rank. Limit results after ranking so
        // an exact match beyond the first thousand rows can still be selected.
        let search = LibraryQuery(query)
        let needle = search.needle
        guard !needle.isEmpty else { return [] }
        let limit = 1000
        var ranks = Array(repeating: [Int](), count: 5)
        for index in rows.indices {
            if Task.isCancelled { return [] }
            let row = rows[index]
            let rank: Int
            if row.infoHash.utf8.count == needle.utf8.count && row.infoHash.caseInsensitiveCompare(needle) == .orderedSame {
                rank = 0
            } else if let range = row.name.localizedStandardRange(of: needle) {
                if range.lowerBound != row.name.startIndex { rank = 2 }
                else { rank = range.upperBound == row.name.endIndex ? 0 : 1 }
            } else if let fallback = search.wordRank(row, missedPhrase: true, includeMetadata: ranks[4].count < limit) {
                rank = fallback
            } else {
                continue
            }
            if ranks[rank].count < limit { ranks[rank].append(index) }
            if ranks[0].count == limit { break }
        }
        var matchesFound: [Match] = []
        for i in ranks.joined().prefix(limit) {
            guard !Task.isCancelled else { return [] }
            matchesFound.append(Match(row: rows[i], offset: i))
        }
        return matchesFound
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
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let stamp = try? SourceScan.fileStamp(file) else { continue }
            found.append(Match(file: file, stamp: stamp))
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
        if let file = match.file {
            guard match.unchangedFile() else { throw Problem("This file changed. Search the folder again.") }
            return file
        }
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
    @SearchState private var showSaved = false

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented, onDismiss: reviewSelection) {
            TorrentSearchPanel(store: store, isPresented: $isPresented, provider: $provider, showSaved: $showSaved,
                               feeds: TorrentSources.shared.sources.filter {
                $0.kind == .feed
            }) { url in
                selection = url
                isPresented = false
            }
        }
        .onReceive(DiscoverySearches.shared.$requested) { requested in
            guard requested else { return }
            Task { @MainActor in
                guard SwellStoreLifetime.active(store), DiscoverySearches.shared.requested else { return }
                DiscoverySearches.shared.didShow()
                isPresented = true
                showSaved = true
            }
        }
    }

    private func reviewSelection() {
        showSaved = false
        guard let selected = selection else { return }
        selection = nil
        SwellNativeActions.shared.enqueue(selected, in: store)
    }
}

/// Keep native search editing and clearing inside the sheet. Only an explicit
/// Return submits a remote search. Ending editing or clearing cannot submit.
struct TorrentQueryField: NSViewRepresentable {
    let prompt: String
    @Binding var text: String
    // Only dedicated search and command sheets should start editing.
    // A filter can appear as soon as the first library snapshot arrives.
    let takesFocus: Bool
    let submit: () -> Void
    let focusResults: () -> Bool
    var moveUp: (() -> Bool)? = nil
    var cancelQuery: (() -> Bool)? = nil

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
            if command == #selector(NSResponder.moveUp(_:)) { return owner.moveUp?() ?? false }
            if command == #selector(NSResponder.cancelOperation(_:)) { return owner.cancelQuery?() ?? false }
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
    var dateLabel = "Indexed"
    var availability: String?
    var matchingFile: String?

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
            // A matching file adds a third line. Keep the swarm counts on
            // the title baseline and let the middle of the name yield first.
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).font(.body.weight(.medium)).truncationMode(.middle)
                    if !detail.isEmpty {
                        Text(verbatim: detail).font(.callout).foregroundStyle(.secondary)
                    }
                    if let matchingFile, !matchingFile.isEmpty {
                        Text(verbatim: matchingFile).font(.caption).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if availability != nil || indexed != nil {
                    VStack(alignment: .trailing, spacing: 3) {
                        if let availability {
                            Text(verbatim: availability).font(.callout).monospacedDigit()
                        }
                        if let indexed {
                            Text(indexed, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                                .font(.callout).foregroundStyle(.secondary)
                                .accessibilityLabel("\(dateLabel) \(indexed.formatted(date: .abbreviated, time: .shortened))")
                        }
                    }
                    .layoutPriority(1)
                }
            }
            .lineLimit(1)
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
    typealias Scope = DiscoverySource
    typealias Ordering = TorrentSearch.Ordering
    private struct FeedOrder: Equatable {
        let request: TorrentSearch.Request
        let order: Ordering
    }
    let store: GUIStore
    @Binding var isPresented: Bool
    @Binding var provider: String
    @Binding var showSaved: Bool
    let feeds: [TorrentSource]
    let review: (URL) -> Void
    @ObservedObject private var searches = DiscoverySearches.shared
    @Environment(\.dismiss) private var dismiss
    @StateObject private var panels = TorrentPanels()
    @StateObject private var library = DiscoveryLibraryChanges(includeDetails: true)
    @FocusState private var resultsFocused: Bool
    @SearchState private var query = ""
    @SearchState private var includeFiles = SearchDefaults().includeFiles
    @SearchState private var grouped = SearchDefaults().grouped
    @SearchState private var obscured = false
    @SearchState private var scope = Scope.dht
    @SearchState private var folder: URL?
    @SearchState private var page = TorrentSearch.Page()
    @SearchState private var selection: String?
    @SearchState private var issue: String?
    @SearchState private var busy = false
    @SearchState private var submitted = false
    @SearchState private var order = Ordering.relevance
    @SearchState private var work: Task<Void, Never>?
    @SearchState private var request: TorrentSearch.Request?
    private var results: [TorrentSearch.Match] { page.matches }
    private var selected: TorrentSearch.Match? { page.match(selection) }
    private var remote: Bool { scope != .library && scope != .folder }
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var key: TorrentSearch.Query {
        let address: String
        if case .feed(let id) = scope { address = feeds.first { $0.id == id }?.location ?? "" }
        else { address = provider }
        return TorrentSearch.Query(scope, term: term, address: address, folder: folder, version: library.version)
    }

    private func active(_ candidate: TorrentSearch.Request) -> Bool {
        !Task.isCancelled && SwellStoreLifetime.active(store) &&
            candidate.accepts(request, current: key, visible: isPresented)
    }

    private var feedOrder: FeedOrder? {
        guard remote, !page.source.isEmpty, page.order != order, let request else { return nil }
        return FeedOrder(request: request, order: order)
    }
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
                Button {
                    showSaved.toggle()
                } label: {
                    Label("Saved", systemImage: searches.saved.contains { $0.unread > 0 } ?
                          "bookmark.fill" : "bookmark")
                }
                .help("Save a search or manage alerts")
                .popover(isPresented: $showSaved) {
                    DiscoverySavedPanel(searches: searches,
                        current: DiscoveryBookmark(term, source: scope, includeFiles: includeFiles), feeds: feeds) { row in
                        let before = key
                        reset()
                        scope = row.source
                        includeFiles = row.includeFiles
                        query = row.query
                        showSaved = false
                        if scope == .library && key == before { queryChanged() }
                    }
                    .neutralInitialFocus()
                }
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
                DhtSearchPane(store: store, query: $query, includeFiles: $includeFiles,
                              grouped: $grouped,
                              isVisible: { isPresented && !obscured && scope == .dht }, review: review)
            } else {
                otherSources
            }
        }
        .padding(20)
        .frame(width: 710, height: 560)
        .background(TorrentPanelAnchor(panels: panels).frame(width: 0, height: 0))
        .onChange(of: key) { _, current in
            // Return can submit a just-edited field before this callback.
            if request?.query != current { queryChanged() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { event in
            guard let window = panels.anchor?.window, event.object as? NSWindow === window else { return }
            let hidden = !window.occlusionState.contains(.visible)
            guard hidden != obscured else { return }
            obscured = hidden
            // Suspend recurring work while the panel is covered. A one-off
            // folder or provider request remains the user's explicit action.
            if scope == .library {
                if hidden { stop() }
                else { queryChanged() }
            }
        }
        .task(id: feedOrder) {
            guard let next = feedOrder, active(next.request) else { return }
            let rows = page.source
            let job = Task.detached(priority: .userInitiated) { TorrentSearch.Page(rows, order: next.order) }
            let sorted = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard active(next.request), next == feedOrder else { return }
            page = sorted
        }
        .onReceive(NotificationCenter.default.publisher(for: .swellStoreClosing)) { note in
            if note.object as? GUIStore === store { stop() }
        }
        .onDisappear { stop() }
    }

    private var otherSources: some View {
        VStack(alignment: .leading, spacing: 12) {
            if scope == .provider {
                VStack(alignment: .leading, spacing: 5) {
                    TextField("https://example.org/search?q={query}", text: $provider)
                        .accessibilityLabel("HTTPS provider URL")
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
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
                                  text: $query, takesFocus: true, submit: search) {
                    guard !results.isEmpty else { return false }
                    resultsFocused = true
                    return true
                }
                .id(scope)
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
                    DiscoveryGroupingToggle(grouped: $grouped)
                    Picker("Sort results by", selection: $order) {
                        ForEach(Ordering.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().fixedSize()
                }
                .controlSize(.small)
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
                Button("Cancel") { stop(); dismiss() }.keyboardShortcut(.cancelAction)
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
                    ContentUnavailableView.search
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
            List(selection: $selection) {
                if remote && grouped {
                    DiscoveryRows(groups: page.groups) {
                        match in resultRow(match)
                    }
                } else {
                    ForEach(results) { match in resultRow(match).tag(match.id) }
                }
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

    private func resultRow(_ match: TorrentSearch.Match) -> some View {
        let detail = match.libraryID != nil ? library.summary(match) : match.detail
        return TorrentSearchRow(icon: match.libraryID != nil ? "tray" : match.item?.magnet == true ? "link" : "doc",
                                title: match.title, detail: match.file == nil ? detail : "",
                                indexed: match.item?.published, dateLabel: "Published")
            .help(match.file?.path ?? (match.title + (match.item == nil ? "" :
                "\nCounts and dates come from the provider. Downloadability favors more seeds relative to demand.")))
    }

    private func open(_ id: String) {
        guard !busy, let match = page.match(id) else { return }
        selection = id
        accept(match)
    }

    private func queryChanged() {
        // Never send a keystroke or scan a folder on a source change.
        let tooLong = term.utf8.count > 512
        if scope == .library, !term.isEmpty, !tooLong {
            startSearch(typing: true)
        } else {
            library.stop()
            reset()
            if tooLong { issue = "Enter a shorter search term." }
        }
    }

    private func choose() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        picker.prompt = "Search Here"
        panels.present(picker) { url in
            guard isPresented, scope == .folder, SwellStoreLifetime.active(store) else { return }
            reset()
            folder = url
        }
    }

    private func cancel() {
        work?.cancel()
        work = nil
        busy = false
        request = nil
    }

    private func stop() {
        cancel()
        library.stop()
    }

    private func reset() {
        cancel()
        issue = nil
        page = TorrentSearch.Page()
        selection = nil
        submitted = false
    }

    private func search() {
        guard canSearch else { return }
        startSearch(typing: false)
    }

    private func startSearch(typing: Bool) {
        guard isPresented, SwellStoreLifetime.active(store) else { return }
        if scope == .library {
            guard !obscured else { return }
            library.watch(store)
        }
        let previous = scope == .library && selected?.libraryID != nil &&
            (request == nil || request?.query.term == term) ? selected : nil
        // Hold the existing library rows in place until their replacements
        // arrive. Actions stay disabled while the displayed results are stale.
        if scope == .library, results.first?.libraryID != nil {
            cancel()
            issue = nil
        } else {
            reset()
        }
        let search = key
        let current = TorrentSearch.Request(query: search)
        request = current
        let ordering = order
        busy = true
        submitted = true
        work = Task {
            if typing {
                do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            }
            guard active(current) else { return }
            let rows = search.source == .library ? store.state.torrents : []
            let job = Task.detached(priority: .userInitiated) { () throws -> TorrentSearch.Page in
                try Task.checkCancellation()
                switch search.source {
                case .dht: return TorrentSearch.Page()
                case .library: return TorrentSearch.Page(TorrentSearch.inLibrary(rows, query: search.term))
                case .folder:
                    guard let folder = search.folder else { throw TorrentSearch.Problem("Choose a folder.") }
                    return try TorrentSearch.Page(TorrentSearch.inFolder(folder, query: search.term))
                case .provider, .feed:
                    let found = try await TorrentSearch.online(search.address, query: search.term)
                    try Task.checkCancellation()
                    return TorrentSearch.Page(found, order: ordering)
                }
            }
            do {
                let found = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                guard active(current) else { return }
                page = found
                if let previous {
                    selection = found.match(previous.id)?.sameTransfer(as: previous) == true ? previous.id : nil
                } else {
                    selection = found.matches.first?.id
                }
            } catch {
                guard active(current) else { return }
                issue = error.localizedDescription
            }
            busy = false
        }
    }

    private func accept() {
        if let selected { accept(selected) }
    }

    private func accept(_ selected: TorrentSearch.Match) {
        guard !busy, let current = request, active(current) else { return }
        if let id = selected.libraryID {
            guard selected.belongs(in: store.state.torrents) else {
                issue = "This transfer changed or was removed. Search the library again."
                return
            }
            store.send(.selectTorrent(torrentId: id))
            dismiss()
            return
        }
        busy = true
        issue = nil
        work = Task {
            guard active(current) else { return }
            let job = Task.detached(priority: .userInitiated) {
                try await TorrentSearch.review(selected, cache: URL.applicationSupportDirectory
                    .appendingPathComponent("CpsTorrent/Sources", isDirectory: true))
            }
            do {
                let url = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                guard active(current) else { return }
                busy = false
                review(url)
            } catch {
                guard active(current) else { return }
                busy = false
                issue = error.localizedDescription
            }
        }
    }
}
