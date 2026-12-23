import AppKit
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

        var checked: Bool { selected == count }
        var symbol: String {
            if checked { return "checkmark.square.fill" }
            return selected == 0 ? "square" : "minus.square.fill"
        }
    }

    private struct PathKey: Hashable {
        let parent: Int?
        let name: String
    }

    static let choices = ["normal", "high", "sequential", "skip"]
    let name: String
    let infoHash: String
    let files: [File]
    private let pieceLength: Int64
    private let hasPadding: Bool
    private var total: Int64 = 0
    private var roots: [Int] = []
    private(set) var nodes: [Node] = []
    private(set) var priorities: [String]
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
            } else {
                let count = nodes[id].children.reduce(0) { $0 + nodes[$1].selected }
                nodes[id].selected = count
            }
        }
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

@MainActor
final class ComposerReview: ObservableObject {
    @Published private(set) var source = ""
    private(set) var created: ComposerSeed?
    @Published private(set) var pending = false
    @Published private(set) var error = ""
    @Published private(set) var searching = false
    @Published var query = "" {
        didSet { search() }
    }
    private(set) var files: ComposerFiles?
    private var decoding: Task<Void, Never>?
    private var filtering: Task<Void, Never>?
    private let dispatch: @MainActor (GUIStore, GUIAction) -> Void

    init(dispatch: @escaping @MainActor (GUIStore, GUIAction) -> Void = { $0.send($1) }) {
        self.dispatch = dispatch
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
        if !store.state.addTorrentPath.isEmpty { request(in: store) }
    }

    private func clearResponse(in store: GUIStore) {
        store.state.addPreviewSource = ""
        store.state.addPreviewJSON = ""
        store.state.addPreviewError = ""
    }

    func request(in store: GUIStore) {
        guard !source.isEmpty, source == Self.input(store.state), !pending else { return }
        if store.state.addTorrentPath.isEmpty { store.state.addMagnetLink = source }
        clearResponse(in: store)
        store.state.addError = ""
        error = ""
        pending = true
        dispatch(store, .previewTorrent)
        acceptResponse(in: store)
    }

    func cancel(in store: GUIStore) {
        if !store.state.addSeedSource.isEmpty { store.state.addSeedSource = "" }
        let requested = pending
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
        if !store.state.addTorrentPath.isEmpty { error = "Reading the file list was stopped." }
    }

    func acceptResponse(in store: GUIStore) {
        guard pending, decoding == nil, store.state.addPreviewSource == source,
              Self.input(store.state) == source else { return }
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
        !source.isEmpty && source == Self.input(state) && !pending &&
            (state.addTorrentPath.isEmpty || files != nil) &&
            (files?.selectedCount != 0 || created?.mode(in: state) != nil)
    }

    func submit(in store: GUIStore) {
        guard canSubmit(store.state) else { return }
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

private struct ComposerFileList: View {
    @ObservedObject var review: ComposerReview
    let readOnly: Bool

    var body: some View {
        if let model = review.files {
            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    let total = model.files.count == 1 ? "1 file" : "\(model.files.count) files"
                    let count = readOnly ? total : "\(model.selectedCount) of \(total)"
                    let size = readOnly ? model.payloadBytes : model.selectedBytes
                    Text("\(count) · \(formatBytes(Double(size)))")
                        .font(.subheadline.monospacedDigit().weight(.medium))
                        .fixedSize()
                    Spacer(minLength: 0)
                    if model.files.count > 8 {
                        if review.searching { ProgressView().controlSize(.small) }
                        TextField("Search files", text: $review.query)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 170)
                            .accessibilityLabel("Search torrent contents")
                    }
                    if readOnly {
                        Label("Read-only", systemImage: "lock.fill").font(.caption).fixedSize()
                    } else {
                        Menu("All Files") {
                            Button("Download All Files") { review.setSelected(true) }
                            Button("Set All to Normal") { review.apply("normal") }
                            Button("Set All to High") { review.apply("high") }
                            Button("Download All Sequentially") { review.apply("sequential") }
                            Button("Skip All Files") { review.apply("skip") }
                        }
                        .fixedSize()
                        .controlSize(.small)
                        .help("Apply to the entire torrent, including files outside search results")
                    }
                }

                ScrollView {
                    LazyVStack(spacing: 0) {
                        if model.visible.isEmpty {
                            Text("No matching files").foregroundStyle(.secondary).padding(.top, 14)
                        } else {
                            ForEach(model.visible, id: \.self) { id in
                                row(id, in: model)
                            }
                        }
                    }
                }
                .frame(height: min(174, max(34, CGFloat(model.nodes.count) * 30 + 4)))
                .disabled(review.searching)
                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func row(_ id: Int, in model: ComposerFiles) -> some View {
        let node = model.nodes[id]
        let label = !model.query.isEmpty ? node.file.map { model.files[$0].path } ?? node.name : node.name
        let priority = node.file.map { model.priorities[$0].capitalized } ?? "Priority"
        return HStack(spacing: 8) {
            Group {
                if node.file == nil {
                    Button { review.toggle(id) } label: {
                        Image(systemName: model.collapsed.contains(id) ? "chevron.right" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 14, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel((model.collapsed.contains(id) ? "Expand " : "Collapse ") + node.name)
                } else {
                    Color.clear.frame(width: 14)
                }
            }
            .padding(.leading, model.query.isEmpty ? CGFloat(min(6, node.depth)) * 14 : 0)

            if !readOnly {
                Button { review.setSelected(!node.checked, at: id) } label: {
                    Image(systemName: node.symbol)
                        .foregroundStyle(node.selected > 0 ? Color.accentColor : Color.secondary)
                        .frame(width: 16, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel((node.checked ? "Skip " : "Download ") + label)
                .accessibilityValue("\(node.selected) of \(node.count) selected")
            }
            Image(systemName: node.file == nil ? "folder.fill" : fileIcon(node.name))
                .foregroundStyle(node.file == nil ? Color.accentColor : Color.secondary)
                .frame(width: 16)
            Text(label)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(!readOnly && node.selected == 0 ? Color.secondary : Color.primary)
                .help(node.file.map { model.files[$0].path } ?? label)
            Spacer(minLength: 4)
            Text(formatBytes(Double(node.bytes))).monospacedDigit().foregroundStyle(.secondary)
            if !readOnly {
                Menu(priority) {
                    ForEach(ComposerFiles.choices, id: \.self) { value in
                        Button(value.capitalized) { review.apply(value, at: id) }
                    }
                }
                .controlSize(.small)
                .frame(width: 92)
                .accessibilityLabel("Priority for " + label)
                .accessibilityValue(priority)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 9)
        .frame(height: 30)
    }
}

struct TorrentComposer: View {
    @ObservedObject var store: GUIStore
    @StateObject private var panels = TorrentPanels()
    @StateObject private var review = ComposerReview()
    @StateObject private var creator = TorrentCreator()
    @ComposerState private var creating = false
    @ComposerState private var volume = ComposerVolume.unknown
    @ComposerState private var mountGeneration = 0

    private var path: String { store.state.addTorrentPath }
    private var source: String { ComposerReview.input(store.state) }
    private var created: ComposerSeed? { review.created }
    private var readOnly: Bool { created?.mode(in: store.state) != nil }
    private var addTitle: String {
        if readOnly { return "Add Seed" }
        return path.isEmpty ? "Add Magnet" : "Add File"
    }

    var body: some View {
        VStack(spacing: 16) {
            Picker("Torrent action", selection: $creating) {
                Text("Add Torrent").tag(false)
                Text("Create Torrent").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 300)
            .disabled(creator.busy)

            if creating {
                TorrentCreationForm(creator: creator, close: close, review: openCreatedFile)
            } else {
                addContent
            }
        }
        .padding(20)
        .frame(width: 586, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor))
        .background(TorrentPanelAnchor(panels: panels).frame(width: 0, height: 0))
        .environmentObject(panels)
        .onChange(of: source, initial: true) { _, value in review.changeSource(value, in: store) }
        .onChange(of: store.state.addPreviewSource) { _, _ in review.acceptResponse(in: store) }
        .onChange(of: store.state.addPreviewJSON) { _, _ in review.acceptResponse(in: store) }
        .onChange(of: store.state.addPreviewError) { _, _ in review.acceptResponse(in: store) }
        .onChange(of: creating) { _, active in
            if active { review.cancel(in: store) }
            else if !path.isEmpty && review.files == nil { review.request(in: store) }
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

    private var addContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                TorrentFilePickerButton(store: store, selectedPath: path) { selected in
                    review.changeSource(selected, in: store, refresh: true)
                }
                if path.isEmpty {
                    Text("or").foregroundStyle(.secondary)
                    TextField("Paste a magnet link", text: $store.state.addMagnetLink)
                        .accessibilityLabel("Magnet link")
                        .textFieldStyle(.roundedBorder)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(review.files?.name ?? lastPathComponent(path)).fontWeight(.medium)
                        Text(path).font(.caption).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
                    Spacer(minLength: 4)
                    Button { store.send(.torrentFileSelected(path: "")) } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear selected torrent file")
                }
            }

            if review.pending {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(path.isEmpty ? "Fetching metadata from peers…" : "Reading torrent file…")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop") { review.stop(in: store) }
                }
            } else if let files = review.files {
                if path.isEmpty { Text(files.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle) }
                ComposerFileList(review: review, readOnly: readOnly)
            } else if path.isEmpty && !source.isEmpty {
                HStack(spacing: 12) {
                    Button("Fetch File List") { review.request(in: store) }
                    Text("Uses cached metadata or contacts peers. You can also add the magnet now.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !review.error.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text(review.error).foregroundStyle(.red).lineLimit(2).help(review.error)
                    if !path.isEmpty { Button("Retry") { review.request(in: store) } }
                }
            }
            Divider()
            destination
            HStack(spacing: 10) {
                Toggle("Start paused", isOn: $store.state.addPaused)
                    .toggleStyle(.checkbox)
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button(addTitle) {
                    review.submit(in: store)
                }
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
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(readOnly ? "Seed from" : (route == nil ? "Download to" : "Default folder"))
                    .font(.subheadline.weight(.medium))
                TextField("~/Downloads", text: displayedFolder)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Folder for this torrent")
                DownloadFolderPicker(store: store, perTransfer: true)
                if let created, created.isCreatedTorrent(path), !readOnly {
                    Button("Use Source Folder") {
                        store.state.addDownloadDir = created.parent
                    }
                    .controlSize(.small)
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
                    Text("In progress").foregroundStyle(.secondary)
                    Text(route.working).lineLimit(1).truncationMode(.middle).help(route.working)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    Text(route.completed).lineLimit(1).truncationMode(.middle).help(route.completed)
                }
                .help("After verification the files move to \(route.completed). Choose another folder to override these settings.")
            }
            if !store.state.addError.isEmpty {
                Text(store.state.addError).foregroundStyle(.red).lineLimit(2).help(store.state.addError)
            } else if !readOnly && review.files?.selectedCount == 0 {
                Text("Select at least one file to add this torrent.").foregroundStyle(.secondary)
            } else if case .missing(let drive) = volume {
                Label("Reconnect “\(drive)” or choose another download folder.", systemImage: "externaldrive.badge.exclamationmark")
                    .foregroundStyle(.orange).lineLimit(2)
            } else if readOnly {
                Text("Rechecks all existing files before seeding. No extra disk space needed.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if case .available(let availableBytes) = volume {
                let required = review.files?.requiredBytes ?? 0
                let low = Double(required) > availableBytes
                HStack(spacing: 6) {
                    if low { Image(systemName: "exclamationmark.triangle.fill") }
                    if required > 0 { Text("Up to \(formatBytes(Double(required))) needed ·") }
                    Text("\(formatBytes(availableBytes)) available")
                }
                .foregroundStyle(low ? Color.orange : Color.secondary)
                .help("Includes pieces shared with skipped files. Existing data may reduce the space needed.")
            } else {
                Text("Available space unknown").foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }
}
