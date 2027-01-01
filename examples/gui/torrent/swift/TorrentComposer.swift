import AppKit
import Combine
import SwiftUI

private typealias ComposerState = SwiftUI.State

/// The bridge supplies validated metainfo. Folder order is for display only.
/// Priorities and byte offsets always follow the original file order.
struct ComposerFiles: Sendable {
    struct File: Decodable, Sendable {
        let path: String
        let length: Int64
        let padLength: Int64?
        let priority: String?
    }

    private struct Metadata: Decodable {
        let name: String
        let infoHash: String
        let pieceLength: Int64?
        let files: [File]
    }

    struct Node: Sendable {
        let name: String
        let depth: Int
        let file: Int?
        var children: [Int] = []
        var count = 0
        var selected = 0
        var bytes: Int64 = 0
        var priority: String?   // nil for a folder containing mixed priorities

        var checked: Bool { selected == count }
    }

    private struct PathKey: Hashable {
        let parent: Int?
        let name: String
    }

    static let choices = ["normal", "high", "sequential", "stream", "skip"]
    let name: String
    let infoHash: String
    let files: [File]
    private let pieceLength: Int64
    private let hasPadding: Bool
    private var total: Int64 = 0
    private var roots: [Int] = []
    private(set) var nodes: [Node] = []
    private(set) var priorities: [String]
    private(set) var commonPriority: String?
    private var preferred: [String]
    private(set) var selectedCount = 0
    private(set) var selectedBytes: Int64 = 0
    private(set) var payloadBytes: Int64 = 0
    private(set) var requiredBytes: Int64 = 0
    private(set) var collapsed = Set<Int>()
    private(set) var visible: [Int] = []
    private(set) var query = ""
    private(set) var edited = false

    init(json: String) throws {
        let metadata = try JSONDecoder().decode(Metadata.self, from: Data(json.utf8))
        guard !metadata.files.isEmpty else { throw TorrentCreation.Problem("No files were found in this torrent.") }
        name = metadata.name
        infoHash = metadata.infoHash
        files = metadata.files
        pieceLength = max(1, metadata.pieceLength ?? 1)
        hasPadding = files.contains { ($0.padLength ?? 0) > 0 }
        priorities = files.map {
            if let value = $0.priority, Self.choices.contains(value) { return value }
            return "normal"
        }
        preferred = priorities
        var paths: [PathKey: Int] = [:]
        for (index, file) in files.enumerated() {
            if index.isMultiple(of: 512) { try Task.checkCancellation() }
            let pad = file.padLength ?? 0
            let parts = file.path.split(separator: "/", omittingEmptySubsequences: false)
            guard let last = parts.last, !file.path.contains("\\"), !file.path.contains("\0"),
                  !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
                  file.length >= 0, pad >= 0,
                  file.length <= Int64.max - total, pad <= Int64.max - total - file.length else {
                throw TorrentCreation.Problem("The file list contains an invalid path or length.")
            }
            total += file.length + pad
            payloadBytes += file.length
            var parent: Int?
            for (depth, part) in parts.dropLast().enumerated() {
                let key = PathKey(parent: parent, name: String(part))
                if let id = paths[key] {
                    guard nodes[id].file == nil else {
                        throw TorrentCreation.Problem("“\(file.path)” uses an existing file as a folder.")
                    }
                    parent = id
                } else {
                    let id = add(Node(name: key.name, depth: depth, file: nil), parent: parent)
                    if depth > 0 && files.count > 250 { collapsed.insert(id) }
                    paths[key] = id
                    parent = id
                }
            }
            let key = PathKey(parent: parent, name: String(last))
            guard paths[key] == nil else {
                throw TorrentCreation.Problem("The torrent uses the path “\(file.path)” more than once.")
            }
            let leaf = Node(name: key.name, depth: parts.count - 1, file: index, count: 1, bytes: file.length)
            paths[key] = add(leaf, parent: parent)
        }
        for id in nodes.indices.reversed() where nodes[id].file == nil {
            for child in nodes[id].children {
                nodes[id].count += nodes[child].count
                nodes[id].bytes += nodes[child].bytes
            }
        }
        recount()
        filter("")
    }

    private mutating func add(_ node: Node, parent: Int?) -> Int {
        let id = nodes.count
        nodes.append(node)
        if let parent { nodes[parent].children.append(id) }
        else { roots.append(id) }
        return id
    }

    mutating func toggle(_ id: Int) {
        guard nodes.indices.contains(id), nodes[id].file == nil else { return }
        if !collapsed.insert(id).inserted { collapsed.remove(id) }
        filter(query)
    }

    mutating func filter(_ text: String) {
        query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            visible = matching(query)
            return
        }
        visible.removeAll(keepingCapacity: true)
        var stack = Array(roots.reversed())
        while let id = stack.popLast() {
            visible.append(id)
            if !collapsed.contains(id) { stack.append(contentsOf: nodes[id].children.reversed()) }
        }
    }

    func matching(_ term: String) -> [Int] {
        var matches: [Int] = []
        for id in nodes.indices {
            if id.isMultiple(of: 256), Task.isCancelled { return [] }
            if let index = nodes[id].file, files[index].path.localizedCaseInsensitiveContains(term) {
                matches.append(id)
            }
        }
        return matches
    }

    mutating func display(_ matches: [Int], for term: String) {
        query = term
        visible = matches
    }

    mutating func apply(_ priority: String, to node: Int? = nil) {
        guard Self.choices.contains(priority) else { return }
        update(priority, to: node)
    }

    mutating func setSelected(_ selected: Bool, to node: Int? = nil) {
        update(selected ? nil : "skip", to: node)
    }

    // A checkbox changes membership. Only a priority menu should replace
    // existing high or sequential choices, including in a mixed folder.
    private mutating func update(_ priority: String?, to node: Int?) {
        if let node, !nodes.indices.contains(node) { return }
        var changed = false
        var stack = node.map { [$0] } ?? roots
        while let id = stack.popLast() {
            if let index = nodes[id].file {
                let next = priority ?? (preferred[index] == "skip" ? "normal" : preferred[index])
                guard next != priorities[index] else { continue }
                if next != "skip" && next != preferred[index] { preferred[index] = next }
                priorities[index] = next
                changed = true
            } else { stack.append(contentsOf: nodes[id].children) }
        }
        guard changed else { return }
        edited = true
        recount()
    }

    func encodedPriorities() throws -> String {
        guard edited else { return "" }
        return String(decoding: try JSONEncoder().encode(priorities), as: UTF8.self)
    }

    private func commonPriority(in ids: [Int]) -> String? {
        guard let first = ids.first, let priority = nodes[first].priority else { return nil }
        return ids.dropFirst().allSatisfy { nodes[$0].priority == priority } ? priority : nil
    }

    private mutating func recount() {
        selectedCount = 0
        selectedBytes = 0
        requiredBytes = 0
        var offset: Int64 = 0
        var nextPiece: Int64 = 0
        var payloadIndex = 0
        var payloadStart: Int64 = 0
        for (index, file) in files.enumerated() {
            let end = offset + file.length
            if priorities[index] != "skip" {
                selectedCount += 1
                selectedBytes += file.length
                if end > offset {
                    // A boundary piece can include bytes of skipped files.
                    // Count each piece once, including a partial final piece.
                    let first = max(nextPiece, offset / pieceLength)
                    let past = 1 + (end - 1) / pieceLength
                    if past > first {
                        let start = first * pieceLength
                        let stop = past > total / pieceLength ? total : past * pieceLength
                        if !hasPadding {
                            requiredBytes += stop - start
                        } else {
                            // v1 may mix shared pieces with aligned files. Sweep
                            // the union of selected spans against payload bytes
                            // only. Both cursors advance monotonically.
                            while payloadIndex < files.count && payloadStart < stop {
                                let payload = files[payloadIndex]
                                let realEnd = payloadStart + payload.length
                                let overlap = min(realEnd, stop) - max(payloadStart, start)
                                if overlap > 0 { requiredBytes += overlap }
                                if realEnd > stop { break }
                                payloadStart = realEnd + (payload.padLength ?? 0)
                                payloadIndex += 1
                            }
                        }
                        nextPiece = past
                    }
                }
            }
            offset = end + (file.padLength ?? 0)
        }

        for id in nodes.indices.reversed() {
            if let index = nodes[id].file {
                nodes[id].selected = priorities[index] == "skip" ? 0 : 1
                nodes[id].priority = priorities[index]
            } else {
                let count = nodes[id].children.reduce(0) { $0 + nodes[$1].selected }
                let priority = commonPriority(in: nodes[id].children)
                nodes[id].selected = count
                nodes[id].priority = priority
            }
        }
        // Include hidden and collapsed files without walking the tree on every redraw.
        commonPriority = commonPriority(in: roots)
    }
}

enum ComposerVolume: Equatable, Sendable {
    case unknown
    case missing(String)
    case available(Double)

    static func check(_ folder: String, read: (String) -> TorrentDrive.Capacity? = TorrentDrive.Capacity.read) -> Self {
        let expanded = (folder as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return .unknown }
        var url = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        let mount = TorrentDrive.root(url.path)
        if mount != "/" {
            // A leftover directory under /Volumes can live on the startup disk.
            guard let capacity = read(mount) else { return .missing(lastPathComponent(mount)) }
            return .available(capacity.free)
        }
        while !FileManager.default.fileExists(atPath: url.path) {
            guard url.path != "/", !Task.isCancelled else { return .unknown }
            url.deleteLastPathComponent()
        }
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
              let free = values.volumeAvailableCapacity, free >= 0 else { return .unknown }
        return .available(Double(free))
    }
}

/// Remember what was created, never whether a button was clicked. Recompute
/// the mode from the current input and destination, including the default.
struct ComposerSeed {
    let parent: String
    private let saved: String
    private let kind: String

    init?(source: TorrentCreation.Source?, saved: URL?) {
        guard let source, let saved else { return nil }
        parent = source.parent.standardizedFileURL.path
        self.saved = saved.standardizedFileURL.path
        kind = source.directory ? "folder" : "file"
    }

    // Keep comparisons lexical. Probing a slow mount here would block typing.
    private func matches(_ text: String, path: String, directory: Bool) -> Bool {
        if text == path { return true }
        let expanded = text == "~" || text.hasPrefix("~/") ? (text as NSString).expandingTildeInPath : text
        guard expanded.hasPrefix("/") else { return false }
        return URL(fileURLWithPath: expanded, isDirectory: directory).standardizedFileURL.path == path
    }

    func isCreatedTorrent(_ path: String) -> Bool {
        matches(path, path: saved, directory: false)
    }

    func mode(in state: GUIState) -> String? {
        guard isCreatedTorrent(state.addTorrentPath) else { return nil }
        if matches(state.addDownloadDir, path: parent, directory: true) { return kind }
        // A newly configured staging folder can also contain these originals.
        // Never let an automatic move claim the creator's own source tree.
        guard let route = CompletionFolders(state, readOnly: false),
              matches(route.working, path: parent, directory: true) else { return nil }
        return kind
    }
}

/// A tracker and the DHT can describe the same participants. Pick one
/// complete estimate, keeping the other available for the source breakdown.
struct ComposerSwarm: Decodable, Equatable {
    enum State: String, Decodable {
        case checking, finished, disabled, unsupported, unavailable, interrupted
        case privateTorrent = "private"
    }

    struct Estimate: Equatable {
        let source: String
        let seeds: Int
        let downloading: Int
        var total: Int { seeds + downloading }
        var breakdown: String {
            "\(seeds.formatted()) \(seeds == 1 ? "seed" : "seeds") · \(downloading.formatted()) downloading"
        }
    }

    let state: State
    let trackerReplies, trackerSeeds, trackerPeers: Int?
    let dhtReplies, dhtSeeds, dhtPeers, observed: Int?

    var estimates: [Estimate] {
        guard state == .checking || state == .finished else { return [] }
        var values = [Estimate]()
        func add(_ name: String, _ replies: Int?, _ seeds: Int?, _ peers: Int?) {
            guard (replies ?? 0) > 0, let seeds, let peers,
                  UInt32(exactly: seeds) != nil, UInt32(exactly: peers) != nil else { return }
            values.append(Estimate(source: name, seeds: seeds, downloading: peers))
        }
        add("Tracker", trackerReplies, trackerSeeds, trackerPeers)
        add("DHT", dhtReplies, dhtSeeds, dhtPeers)
        return values
    }

    var best: Estimate? { estimates.max { $0.total < $1.total } }

    var summary: String {
        switch state {
        case .privateTorrent: return "Private torrent · check skipped"
        case .disabled: return "Disabled in Settings"
        case .unsupported: return "No supported swarm sources"
        case .interrupted: return "Check interrupted"
        case .unavailable: return "Estimate unavailable"
        case .checking, .finished:
            // Some DHT nodes only supply contacts, without a seed/peer split.
            if let observed, observed > (best?.total ?? 0) {
                return "At least \(observed.formatted()) \(observed == 1 ? "peer" : "peers") seen · DHT"
            }
            if let best {
                let count = best.total == 1 ? "1 peer" : "\(best.total.formatted()) peers"
                return "≈ \(count) · \(best.breakdown) · \(best.source)"
            }
            return state == .checking ? "Checking…" : "Estimate unavailable"
        }
    }

    var explanation: String {
        var lines = estimates.map { "\($0.source) · \($0.breakdown)" }
        if (state == .checking || state == .finished), let observed, observed > 0 {
            lines.append("Distinct DHT contacts · \(observed.formatted())")
        }
        if lines.isEmpty { return summary }
        lines.append("Sources can overlap and counts may be out of date. Swell shows the largest estimate.")
        return lines.joined(separator: "\n")
    }
}

@MainActor
final class ComposerReview: ObservableObject {
    // Keep only form inputs. Holding a complete GUIState across batches
    // forces the transfer arrays to copy on every indexed update.
    private struct Inputs: Equatable {
        let magnet, path, source, preview, swarm, previewError, error, duplicate: String
        let folder, defaultFolder, incomplete, completed: String
        let paused: Bool
        let existing: Torrent?

        init(_ state: GUIState) {
            magnet = state.addMagnetLink
            path = state.addTorrentPath
            source = state.addPreviewSource
            preview = state.addPreviewJSON
            swarm = state.addSwarmJSON
            previewError = state.addPreviewError
            error = state.addError
            duplicate = state.duplicateInfo
            folder = state.addDownloadDir
            defaultFolder = state.downloadDir
            incomplete = state.incompleteDir
            completed = state.completedDir
            paused = state.addPaused
            existing = DuplicateReview.read(state.duplicateInfo).flatMap { item in
                state.torrents.first { $0.id == item.id }
            }
        }
    }

    private var updates: AnyCancellable?
    @Published private(set) var source = ""
    private(set) var created: ComposerSeed?
    @Published private(set) var pending = false
    @Published private(set) var swarm: ComposerSwarm?
    @Published private(set) var error = ""
    @Published private(set) var searching = false
    @Published var query = "" {
        didSet { search() }
    }
    private(set) var files: ComposerFiles?
    private var automatic: Task<Void, Never>?
    private var decoding: Task<Void, Never>?
    private var filtering: Task<Void, Never>?
    private let dispatch: @MainActor (GUIStore, GUIAction) -> Void

    init(dispatch: @escaping @MainActor (GUIStore, GUIAction) -> Void = { $0.send($1) }) {
        self.dispatch = dispatch
    }

    convenience init(observing store: GUIStore) {
        self.init()
        updates = store.$state.map(Inputs.init).removeDuplicates().dropFirst()
            .sink { [weak self, weak store] _ in
                guard store?.libraryWindow.covered == false else { return }
                self?.objectWillChange.send()
            }
    }

    static func input(_ state: GUIState) -> String {
        if !state.addTorrentPath.isEmpty { return state.addTorrentPath }
        return state.addMagnetLink.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func search() {
        filtering?.cancel()
        filtering = nil
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, let snapshot = files else {
            files?.filter("")
            searching = false
            return
        }
        searching = true
        filtering = Task.detached(priority: .userInitiated) { [weak self] in
            if snapshot.files.count > 1_000 {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            let matches = snapshot.matching(term)
            await self?.show(matches, term: term)
        }
    }

    private func show(_ matches: [Int], term: String) {
        guard !Task.isCancelled else { return }
        // Only the visible IDs belong to the search result. Keep any priority
        // edits made while the background scan was in progress.
        files?.display(matches, for: term)
        searching = false
        filtering = nil
    }

    func changeSource(_ next: String, in store: GUIStore, refresh: Bool = false,
                      created seed: ComposerSeed? = nil) {
        guard refresh || next != source else { return }
        cancel(in: store)
        // The creator may start hashing a second file while this review is
        // still open. Keep protection of the first source with its draft.
        if let seed { created = seed }
        if created?.isCreatedTorrent(next) != true { created = nil }
        source = next
        files = nil
        query = ""
        error = ""
        store.state.addError = ""
        store.state.addFilePriorities = ""
        clearResponse(in: store)
        swarm = nil
        resume(in: store)
    }

    func resume(in store: GUIStore) {
        guard !source.isEmpty, files == nil, !pending, automatic == nil,
              source == Self.input(store.state) else { return }
        if !store.state.addTorrentPath.isEmpty {
            request(in: store)
            return
        }
        // Validate the topic before starting network work and let a paste or
        // a series of edits settle into a single request.
        guard TorrentFeed.magnetKey(source, maxBytes: 65_536) != nil else { return }
        automatic = Task { [weak self, weak store, source] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled, let self, let store, self.source == source else { return }
            self.automatic = nil
            self.request(in: store)
        }
    }

    private func clearResponse(in store: GUIStore) {
        store.state.addPreviewSource = ""
        store.state.addPreviewJSON = ""
        store.state.addPreviewError = ""
        store.state.addSwarmJSON = ""
    }

    func request(in store: GUIStore) {
        guard !source.isEmpty, source == Self.input(store.state), !pending else { return }
        automatic?.cancel()
        automatic = nil
        if store.state.addTorrentPath.isEmpty { store.state.addMagnetLink = source }
        clearResponse(in: store)
        store.state.addError = ""
        error = ""
        swarm = nil
        pending = true
        dispatch(store, .previewTorrent)
        acceptResponse(in: store)
    }

    func cancel(in store: GUIStore) {
        if !store.state.addSeedSource.isEmpty { store.state.addSeedSource = "" }
        automatic?.cancel()
        automatic = nil
        let requested = pending || swarm?.state == .checking
        if swarm?.state == .checking { swarm = nil }
        pending = false
        if filtering != nil { query = "" }
        decoding?.cancel()
        decoding = nil
        if requested {
            dispatch(store, .cancelPreview)
            clearResponse(in: store)
        }
    }

    func stop(in store: GUIStore) {
        cancel(in: store)
        error = store.state.addTorrentPath.isEmpty ? "Metadata lookup stopped." : "Reading the file list was stopped."
    }

    func acceptResponse(in store: GUIStore) {
        guard store.state.addPreviewSource == source, Self.input(store.state) == source else { return }
        if (pending || swarm?.state == .checking), !store.state.addSwarmJSON.isEmpty {
            swarm = try? JSONDecoder().decode(ComposerSwarm.self, from: Data(store.state.addSwarmJSON.utf8))
            store.state.addSwarmJSON = ""
        }
        guard pending, decoding == nil else { return }
        if !store.state.addPreviewError.isEmpty {
            error = store.state.addPreviewError
            pending = false
            clearResponse(in: store)
            return
        }
        let json = store.state.addPreviewJSON
        guard !json.isEmpty else { return }
        // Avoid sending a large JSON response back on every later action.
        clearResponse(in: store)
        decoding = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let files = try ComposerFiles(json: json)
                await self?.finishPreview(files, message: "")
            } catch {
                await self?.finishPreview(nil, message: "Could not read the file list. \(error.localizedDescription)")
            }
        }
    }

    func finishPreview(_ decoded: ComposerFiles?, message: String) {
        guard pending, !Task.isCancelled else { return }
        objectWillChange.send()
        files = decoded
        error = message
        pending = false
        decoding = nil
    }

    func toggle(_ id: Int) {
        objectWillChange.send()
        files?.toggle(id)
    }

    func apply(_ value: String, at node: Int? = nil) {
        objectWillChange.send()
        files?.apply(value, to: node)
    }

    func setSelected(_ selected: Bool, at node: Int? = nil) {
        objectWillChange.send()
        files?.setSelected(selected, to: node)
    }

    func destinationChanged(in store: GUIStore) {
        store.state.addError = ""
        if !store.state.addSeedSource.isEmpty { store.state.addSeedSource = "" }
    }

    func canSubmit(_ state: GUIState) -> Bool {
        !source.isEmpty && source == Self.input(state) &&
            (state.addTorrentPath.isEmpty || (!pending && files != nil)) &&
            (files?.selectedCount != 0 || created?.mode(in: state) != nil)
    }

    func submit(in store: GUIStore) {
        guard canSubmit(store.state) else { return }
        automatic?.cancel()
        automatic = nil
        let seed = created?.mode(in: store.state) ?? ""
        let chosenFolder = store.state.addDownloadDir
        if !seed.isEmpty, let created { store.state.addDownloadDir = created.parent }
        if store.state.addTorrentPath.isEmpty { store.state.addMagnetLink = source }
        defer {
            if !seed.isEmpty { store.state.addDownloadDir = chosenFolder }
            store.state.addFilePriorities = ""
            store.state.addSeedSource = ""
        }
        do {
            // Read-only seeds recheck every piece. Keep the download choices
            // in the preview in case the user switches back to another folder.
            store.state.addFilePriorities = seed.isEmpty ? try files?.encodedPriorities() ?? "" : ""
            store.state.addSeedSource = seed
            dispatch(store, store.state.addTorrentPath.isEmpty ? .addTorrentFromMagnet : .addTorrentFromFile)
        } catch {
            self.error = "Could not save your file choices. \(error.localizedDescription)"
        }
    }
}

/// Keep the action row in the same position in the add, create and review flows.
struct TorrentSheetActions<Actions: View>: View {
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8, content: actions)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
        }
    }
}

struct TorrentSourceSummary: View {
    let name: String
    let path: String
    let symbol: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name).font(.headline)
                Text(verbatim: path).font(.callout).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(path)
        .accessibilityElement(children: .combine)
    }
}

struct TorrentSheetIssue: View {
    let message: String

    var body: some View {
        Label {
            Text(verbatim: message)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .help(message)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .font(.callout)
    }
}

private struct ComposerFileList: View {
    @ObservedObject var review: ComposerReview
    let readOnly: Bool

    var body: some View {
        if let model = review.files {
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        summary(model)
                        Spacer(minLength: 0)
                        controls(model)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        summary(model)
                        HStack(spacing: 8) { controls(model) }
                    }
                }
                List(model.visible, id: \.self) { id in
                    row(id, in: model)
                        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 12))
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .environment(\.defaultMinListRowHeight, 30)
                .frame(height: CGFloat(min(6, max(1, model.nodes.count))) * 30 + 2)
                .disabled(review.searching)
                .accessibilityLabel("Torrent contents")
                .overlay {
                    if model.visible.isEmpty {
                        Text("No matching files").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func summary(_ model: ComposerFiles) -> some View {
        let total = model.files.count == 1 ? "1 file" : "\(model.files.count) files"
        let count = readOnly ? total : "\(model.selectedCount) of \(total) selected"
        let bytes = readOnly ? model.payloadBytes : model.selectedBytes
        return HStack(spacing: 8) {
            Text(count).font(.headline)
            Text(formatBytes(Double(bytes))).foregroundStyle(.secondary)
            if model.files.count > 8 {
                // Reserve the spinner's space so searching never moves the field.
                ZStack {
                    if review.searching {
                        ProgressView().controlSize(.small).accessibilityLabel("Searching files")
                    }
                }
                .frame(width: 16, height: 16)
            }
        }
        .monospacedDigit()
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func controls(_ model: ComposerFiles) -> some View {
        if model.files.count > 8 {
            TextField("Search files", text: $review.query)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 132, idealWidth: 148, maxWidth: 212)
                .accessibilityLabel("Search torrent contents")
        }
        if readOnly {
            Label("Read-only", systemImage: "lock").foregroundStyle(.secondary).fixedSize()
        } else {
            Menu("All Files") {
                Button("Download All Files") { review.setSelected(true) }
                    .disabled(model.selectedCount == model.files.count)
                Divider()
                FilePriorityPicker(priority: model.commonPriority) { review.apply($0) }
            }
            .fixedSize()
            .help("Apply to the entire torrent, including files outside search results")
        }
    }

    private func selection(_ id: Int, node: ComposerFiles.Node, label: String) -> some View {
        // The two aggregate states (all and any) let the native checkbox
        // display mixed folders without building a binding for each child.
        let mixed = node.selected > 0 && !node.checked
        let all = Binding(get: { node.checked }, set: { review.setSelected(mixed || $0, at: id) })
        let states = mixed ? [all, .constant(true)] : [all]
        return Toggle("Download " + label, sources: states, isOn: \.self)
            .labelsHidden()
            .toggleStyle(.checkbox)
            .accessibilityValue("\(node.selected) of \(node.count) selected")
    }

    private func priority(_ id: Int, current: String?, label: String) -> some View {
        Picker("Priority for " + label, selection: Binding(
            get: { current }, set: { if let value = $0 { review.apply(value, at: id) } }
        )) {
            if current == nil { Text("Mixed").tag(String?.none).disabled(true) }
            ForEach(ComposerFiles.choices, id: \.self) { choice in
                Text(choice.capitalized).tag(Optional(choice))
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .help(current == nil
            ? "Apply one priority to every file in this folder."
            : "Stream prioritizes upcoming pieces by deadline. Sequential requests pieces in file order.")
    }

    private func row(_ id: Int, in model: ComposerFiles) -> some View {
        let node = model.nodes[id]
        let fullPath = node.file.map { model.files[$0].path } ?? node.name
        let label = model.query.isEmpty ? node.name : fullPath
        let collapsed = model.collapsed.contains(id)
        return HStack(spacing: 7) {
            Group {
                if node.file == nil {
                    Button { review.toggle(id) } label: {
                        Image(systemName: collapsed ? "chevron.forward" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .frame(width: 14, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel((collapsed ? "Expand " : "Collapse ") + node.name)
                } else {
                    Color.clear.frame(width: 14).accessibilityHidden(true)
                }
            }
            .padding(.leading, model.query.isEmpty ? CGFloat(min(6, node.depth)) * 14 : 0)

            if !readOnly { selection(id, node: node, label: fullPath) }
            Image(systemName: node.file == nil ? "folder.fill" : fileIcon(node.name))
                .foregroundStyle(node.file == nil ? Color.accentColor : Color.secondary)
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(verbatim: label)
                .fontWeight(node.file == nil ? .medium : .regular)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(!readOnly && node.selected == 0 ? Color.secondary : Color.primary)
                .help(fullPath)
            Spacer(minLength: 4)
            Text(formatBytes(Double(node.bytes)))
                .monospacedDigit().foregroundStyle(.secondary).fixedSize()
            if !readOnly {
                priority(id, current: node.priority, label: fullPath)
                    .controlSize(.small)
                    .frame(width: 110, alignment: .trailing)
            }
        }
        .frame(minHeight: 28)
    }
}

/// The bridge retains the URLs and issues a new ticket when the verified
/// identity or tracker proposal changes. This sheet only needs display hosts.
struct DuplicateReview: Decodable, Equatable {
    let ticket, id: Int
    let hosts: [String]
    let privateTorrent, verified: Bool

    static func read(_ raw: String) -> Self? {
        guard !raw.isEmpty,
              let value = try? JSONDecoder().decode(Self.self, from: Data(raw.utf8)),
              value.ticket > 0 else { return nil }
        return value
    }

    enum Choice: String, Encodable { case show, resume, merge, locate, cancel }

    private struct Answer: Encodable {
        let ticket: Int
        let choice: Choice
        let folder: String?
    }

    func offersMerge(_ item: Torrent) -> Bool {
        item.id == id && verified && !privateTorrent && !item.protocolPrivate && !hosts.isEmpty
    }

    func answer(_ choice: Choice, in state: GUIState, target: LibraryTransferIdentity?,
                folder: URL? = nil) -> GUIAction? {
        guard state.showAddTorrent, Self.read(state.duplicateInfo) == self else { return nil }
        if choice != .cancel {
            guard let target, let item = state.torrents.first(where: { $0.id == id }),
                  target.matches(item) else { return nil }
            if choice != .show {
                guard item.canRevise, !item.openingSource else { return nil }
                switch choice {
                case .merge: guard offersMerge(item) else { return nil }
                case .resume: guard item.canResumeFromMenu else { return nil }
                case .locate: guard verified, folder?.isFileURL == true else { return nil }
                default: return nil
                }
            }
        }
        let reply = Answer(ticket: ticket, choice: choice, folder: choice == .locate ? folder?.path : nil)
        guard let data = try? JSONEncoder().encode(reply) else { return nil }
        return .library([], "duplicate", String(decoding: data, as: UTF8.self))
    }
}

private struct DuplicateTransferSheet: View {
    let store: GUIStore
    let review: DuplicateReview
    let item: Torrent?
    let error: String
    @EnvironmentObject private var panels: TorrentPanels

    private func resolve(_ choice: DuplicateReview.Choice, folder: URL? = nil) {
        guard SwellStoreLifetime.active(store),
              let action = review.answer(choice, in: store.state, target: item.map(LibraryTransferIdentity.init),
                                         folder: folder) else { return }
        store.send(action)
    }

    private func locate() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = "Use Existing Files"
        panel.prompt = "Check Files"
        panel.message = "Choose the folder containing the existing download. Swell will check the files in place."
        panels.present(panel) { url in resolve(.locate, folder: url) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let item {
                TorrentSourceSummary(name: item.name, path: item.downloadDir, symbol: "folder")
                if review.offersMerge(item) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Additional Trackers").font(.headline)
                            Spacer()
                            Button(review.hosts.count == 1 ? "Merge Tracker" : "Merge \(review.hosts.count) Trackers") {
                                resolve(.merge)
                            }
                            .disabled(!item.canRevise || item.openingSource)
                        }
                        ScrollView {
                            Text(verbatim: review.hosts.joined(separator: "\n"))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .frame(maxHeight: 80)
                        .fixedSize(horizontal: false, vertical: true)
                        Text("Announcing to these trackers shares your IP address and this torrent’s info hash.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
                } else {
                    Text(review.privateTorrent || item.protocolPrivate
                         ? "Swell keeps the original trackers for private torrents."
                         : review.verified ? "The original transfer already has these files in its list."
                         : "File and tracker options require verified metadata.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("This transfer is no longer in the library. Close the review and add it again.")
            }
            if !error.isEmpty {
                Text(verbatim: error).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                if let item, review.verified {
                    Button("Use Existing Files…", action: locate)
                        .disabled(!item.canRevise || item.openingSource)
                }
                Spacer()
                Button("Cancel") { resolve(.cancel) }.keyboardShortcut(.cancelAction)
                if let item {
                    if item.canResumeFromMenu { Button("Resume") { resolve(.resume) } }
                    Button("Show Existing") { resolve(.show) }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding([.horizontal, .bottom], 20)
    }
}

struct TorrentComposer: View {
    let store: GUIStore
    @StateObject private var panels = TorrentPanels()
    @StateObject private var review: ComposerReview
    @StateObject private var creator = TorrentCreator()
    @ComposerState private var creating = false
    @ComposerState private var volume = ComposerVolume.unknown
    @ComposerState private var mountGeneration = 0
    @FocusState private var magnetFocused: Bool

    init(store: GUIStore) {
        self.store = store
        _review = StateObject(wrappedValue: ComposerReview(observing: store))
    }

    private var path: String { store.state.addTorrentPath }
    private var source: String { ComposerReview.input(store.state) }
    private var created: ComposerSeed? { review.created }
    private var readOnly: Bool { created?.mode(in: store.state) != nil }
    private var title: String {
        if creating { return creator.saved == nil ? "Create Torrent" : "Torrent Saved" }
        if readOnly { return "Seed Existing Files" }
        return review.files == nil ? "Add Torrent" : "Review Torrent"
    }

    private var addTitle: String {
        if readOnly { return "Add Seed" }
        return path.isEmpty && !source.isEmpty ? "Add Magnet" : "Add Torrent"
    }

    var body: some View {
        // Reconcile responses that arrived while the sheet was hidden.
        let _ = store.libraryWindow.covered
        let duplicate = DuplicateReview.read(store.state.duplicateInfo)
        let needsInput = source.isEmpty && duplicate == nil
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: duplicate != nil ? "doc.on.doc" : creating ? "doc.badge.plus" : readOnly ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .font(.system(size: 28, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text(duplicate != nil ? "Already in Library" : title)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if duplicate == nil {
                    Picker("Torrent action", selection: $creating) {
                        Text("Add").tag(false).help("Add a torrent file or magnet link")
                        Text("Create").tag(true).help("Create a torrent from a file or folder")
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .disabled(creator.busy)
                }
            }
            .padding(20)

            if let duplicate {
                DuplicateTransferSheet(store: store, review: duplicate,
                    item: store.state.torrents.first { $0.id == duplicate.id }, error: store.state.addError)
            } else if creating {
                TorrentCreationForm(creator: creator, close: close, review: openCreatedFile)
            } else {
                addContent
            }
        }
        .controlSize(.regular)
        .frame(minWidth: 560, idealWidth: 640, maxWidth: 800, alignment: .leading)
        .background(TorrentPanelAnchor(panels: panels).frame(width: 0, height: 0))
        .environmentObject(panels)
        // Only a blank Add sheet is a typing task. AppKit otherwise picks
        // the Add/Create switch before the magnet field's default focus.
        .neutralInitialFocus(!needsInput)
        .onAppear {
            if needsInput { magnetFocused = true }
        }
        .onChange(of: source, initial: true) { _, value in
            if !creating && duplicate == nil { review.changeSource(value, in: store) }
        }
        .onChange(of: store.state.addPreviewSource) { _, _ in review.acceptResponse(in: store) }
        .onChange(of: store.state.addPreviewJSON) { _, _ in review.acceptResponse(in: store) }
        .onChange(of: store.state.addPreviewError) { _, _ in review.acceptResponse(in: store) }
        .onChange(of: store.state.addSwarmJSON) { _, _ in review.acceptResponse(in: store) }
        .onChange(of: creating) { _, active in
            // A completed file list is bound to the reviewed hash in the
            // bridge. Keep that binding while finishing a short swarm check.
            if active {
                if review.files == nil { review.cancel(in: store) }
            }
            else if review.source != source { review.changeSource(source, in: store) }
            else { review.resume(in: store) }
        }
        .onDisappear {
            review.cancel(in: store)
            creator.cancel()
        }
    }

    private func close() {
        review.cancel(in: store)
        creator.cancel()
        store.send(.hideAddTorrent)
    }

    private func openCreatedFile(_ url: URL) {
        guard let seed = ComposerSeed(source: creator.source, saved: url) else { return }
        store.send(.torrentFileSelected(path: url.path))
        review.changeSource(url.path, in: store, refresh: true, created: seed)
        creating = false
    }

    private var filePicker: some View {
        TorrentFilePickerButton(store: store, selectedPath: path) { selected in
            review.changeSource(selected, in: store, refresh: true)
        }
    }

    private var sourceEntry: some View {
        VStack(alignment: .leading, spacing: 8) {
            if path.isEmpty {
                Text(review.files?.name ?? "Magnet Link or Torrent File")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(review.files?.name ?? "Add a magnet link or a .torrent file")
                HStack(spacing: 10) {
                    TextField("Paste a magnet link", text: store.setting(\.addMagnetLink))
                        .accessibilityLabel("Magnet link")
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .focused($magnetFocused)
                    Text("or").foregroundStyle(.secondary)
                    filePicker
                }
            } else {
                HStack(spacing: 10) {
                    TorrentSourceSummary(name: review.files?.name ?? lastPathComponent(path),
                                         path: path, symbol: "doc")
                    filePicker
                    Button {
                        store.send(.torrentFileSelected(path: ""))
                    } label: {
                        Label("Clear selected torrent file", systemImage: "xmark.circle.fill")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Clear this file to enter a magnet link")
                }
            }

            if review.pending {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(path.isEmpty ? "Fetching torrent metadata…" : "Reading torrent file…")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop") { review.stop(in: store) }
                }
            }
            if let swarm = review.swarm {
                HStack(spacing: 8) {
                    if swarm.state == .checking && !review.pending {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                    } else {
                        Image(systemName: "person.3").accessibilityHidden(true)
                    }
                    Text("Swarm").fontWeight(.medium)
                    Text(swarm.summary)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
                .help(swarm.explanation)
            }
            if !review.error.isEmpty {
                HStack(spacing: 12) {
                    TorrentSheetIssue(message: review.error)
                    Spacer(minLength: 0)
                    Button("Retry") { review.request(in: store) }
                }
            }
        }
    }

    private var addContent: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                sourceEntry
                if !review.pending, review.files != nil {
                    ComposerFileList(review: review, readOnly: readOnly)
                }
                destination
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)

            TorrentSheetActions {
                Toggle("Start paused", isOn: store.setting(\.addPaused))
                    .toggleStyle(.checkbox)
                Spacer()
                Button("Cancel", role: .cancel, action: close)
                    .keyboardShortcut(.cancelAction)
                Button(addTitle) { review.submit(in: store) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!review.canSubmit(store.state))
            }
        }
    }

    private var destination: some View {
        let route = CompletionFolders(store.state, readOnly: readOnly)
        let seedParent = readOnly ? created?.parent : nil
        let working = seedParent ?? route?.working ?? store.state.addDownloadDir
        let displayedFolder = Binding(get: { seedParent ?? store.state.addDownloadDir },
                                      set: { store.state.addDownloadDir = $0 })
        let label = readOnly ? "Seed from" : (route == nil ? "Download to" : "Default folder")
        return VStack(alignment: .leading, spacing: 7) {
            Text(label).font(.headline)
            HStack(spacing: 10) {
                Image(systemName: "folder.fill").foregroundStyle(.cyan.gradient).accessibilityHidden(true)
                TextField("~/Downloads", text: displayedFolder)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .accessibilityLabel(label)
                DownloadFolderPicker(store: store, perTransfer: true)
                if let created, created.isCreatedTorrent(path), !readOnly {
                    Button("Use Source Folder") {
                        store.state.addDownloadDir = created.parent
                    }
                    .fixedSize()
                    .help("Recheck and seed the original files in read-only mode from " + created.parent)
                }
            }
            .onChange(of: store.state.addDownloadDir) { _, _ in review.destinationChanged(in: store) }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
                mountGeneration += 1
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
                mountGeneration += 1
            }
            .task(id: "\(mountGeneration)-\(working)") {
                let folder = working
                volume = .unknown
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                let result = await Task.detached(priority: .utility) { ComposerVolume.check(folder) }.value
                if !Task.isCancelled { volume = result }
            }
            if let route {
                HStack(spacing: 5) {
                    Text("Download to").foregroundStyle(.secondary).fixedSize()
                    Text(route.working).lineLimit(1).truncationMode(.middle).help(route.working)
                    Text("then move to").foregroundStyle(.secondary).fixedSize()
                    Text(route.completed).lineLimit(1).truncationMode(.middle).help(route.completed)
                }
                .font(.callout)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Download to \(route.working), then move verified files to \(route.completed)")
                .help("After verification the files move to \(route.completed). Choose another folder to override these settings.")
            }
            destinationStatus
                .font(.callout)
        }
    }

    @ViewBuilder private var destinationStatus: some View {
        if !store.state.addError.isEmpty {
            TorrentSheetIssue(message: store.state.addError)
        } else if !readOnly && review.files?.selectedCount == 0 {
            Text("Select at least one file to add this torrent.").foregroundStyle(.secondary)
        } else if case .missing(let drive) = volume {
            TorrentSheetIssue(message: "Reconnect “\(drive)” or choose another download folder.")
        } else if readOnly {
            Text("Files are verified before seeding. Choose another folder to download a copy.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if case .available(let availableBytes) = volume {
            let required = review.files?.requiredBytes ?? 0
            let low = Double(required) > availableBytes
            HStack(spacing: 6) {
                if low {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).accessibilityHidden(true)
                    Text("Low disk space").fontWeight(.medium)
                }
                if required > 0 { Text("Up to \(formatBytes(Double(required))) needed ·") }
                Text("\(formatBytes(availableBytes)) available")
            }
            .foregroundStyle(low ? Color.primary : Color.secondary)
            .help("Includes pieces shared with skipped files. Existing data may reduce the space needed.")
        } else {
            Text("Available space unknown").foregroundStyle(.secondary)
        }
    }
}
