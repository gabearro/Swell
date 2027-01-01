import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Finder and URL opens require individual confirmation. A second open must
/// leave the current sheet, its destination and any validation errors intact.
@MainActor
final class TorrentOpenQueue: ObservableObject {
    @Published private var urls: [URL] = []

    private var closed = false
    private weak var owner: GUIStore?
    private var wasBound = false

    // SwiftUI can retain the queue when it replaces a library host. Keep
    // initial URL events, but never carry old drafts across library stores.
    func bind(_ store: GUIStore) {
        guard SwellStoreLifetime.active(store), owner !== store else { return }
        if wasBound || closed { urls.removeAll() }
        owner = store
        wasBound = true
        closed = false
    }

    private func accepts(_ store: GUIStore) -> Bool {
        !closed && (!wasBound || owner === store) && SwellStoreLifetime.active(store)
    }

    func enqueue(_ url: URL, in state: GUIState? = nil) {
        guard !closed, let source = TorrentDropModifier.source(url), !urls.contains(url) else { return }
        // Finder can send both a URL-open event and a Services invocation.
        // Never replace an active draft or queue a second review of it.
        if let state, state.showAddTorrent,
           source == (url.isFileURL ? state.addTorrentPath : state.addMagnetLink) { return }
        urls.append(url)
    }

    func close() {
        closed = true
        urls.removeAll()
    }

    func ready(in state: GUIState) -> Bool {
        !urls.isEmpty && state.pollActive && !state.showAddTorrent &&
            !state.showSettings && !state.showRemoveConfirm
    }

    func ready(in store: GUIStore, controls: TorrentLibraryControls, location: TorrentLocationFlow) -> Bool {
        accepts(store) && ready(in: store.state) &&
            LibraryCommandContext.canPresent(store, controls, location)
    }

    func presentNext(in store: GUIStore) {
        guard accepts(store), ready(in: store.state) else { return }
        let url = urls.removeFirst()
        store.send(.showAddTorrent)
        if url.isFileURL {
            store.state.addTorrentPath = url.path
        } else {
            store.state.addMagnetLink = url.absoluteString
        }
    }
}

/// Coalesce the asynchronous item-provider callbacks for a Finder drop.
/// A slow provider must not hold up the files that are already available.
@MainActor
final class TorrentDropBatch {
    private let send: ([String]) -> Void
    private var waiting: Set<Int>
    private var pending = [Int: String]()
    private var timeout: Task<Void, Never>?

    init(count: Int, send: @escaping ([String]) -> Void) {
        waiting = Set(0..<count)
        self.send = send
    }

    func receive(_ source: String?, at index: Int) {
        guard waiting.remove(index) != nil else { return }
        pending[index] = source
        if waiting.isEmpty {
            flush()
        } else if timeout == nil && !pending.isEmpty {
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                self?.flush()
            }
        }
    }

    func flush() {
        timeout?.cancel()
        timeout = nil
        let sources = pending.keys.sorted().compactMap { pending[$0] }
        pending.removeAll(keepingCapacity: !waiting.isEmpty)
        for start in stride(from: 0, to: sources.count, by: 128) {
            send(Array(sources[start..<min(start + 128, sources.count)]))
        }
    }
}

struct TorrentDropModifier: ViewModifier {
    let store: GUIStore
    let ready: Bool
    @EnvironmentObject private var controls: TorrentLibraryControls
    @StateObject private var opens = TorrentOpenQueue()
    @StateObject private var location = TorrentLocationFlow()

    nonisolated static func source(_ url: URL) -> String? {
        if SwellFinder.local(url), url.pathExtension.lowercased() == "torrent" { return url.path }
        if url.scheme?.lowercased() == "magnet" { return url.absoluteString }
        return nil
    }

    nonisolated static func source(_ data: Data, type: UTType) -> String? {
        if type == .plainText {
            let text = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.lowercased().hasPrefix("magnet:?") ? text : nil
        }
        guard let url = URL(dataRepresentation: data, relativeTo: nil) else { return nil }
        return source(url)
    }

    static func dropAction(_ sources: [String]) -> GUIAction? {
        // Even a single provider can resolve after the Add sheet opens.
        // Use the drop payload so its late result cannot replace that draft.
        guard !sources.isEmpty, let data = try? JSONEncoder().encode(sources) else { return nil }
        return .dropTorrents(sources: String(decoding: data, as: UTF8.self))
    }

    private var canOpen: Bool {
        ready && opens.ready(in: store, controls: controls, location: location)
    }

    private func presentPendingOpen() {
        // SwiftUI can clear the presentation binding before AppKit detaches
        // the sheet. Retry on didEndSheet instead of racing that dismissal.
        guard canOpen,
              !NSApplication.shared.windows.contains(where: { $0.attachedSheet != nil }) else { return }
        opens.presentNext(in: store)
    }

    func body(content: Content) -> some View {
        let types: [UTType] = [.fileURL, .url, .plainText]
        content.onDrop(of: types, isTargeted: nil) { [store] providers in
            let items = providers.compactMap { provider -> (NSItemProvider, UTType)? in
                types.first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) })
                    .map { (provider, $0) }
            }
            let batch = TorrentDropBatch(count: items.count) { [weak store] sources in
                guard let store, SwellStoreLifetime.active(store), let action = Self.dropAction(sources) else { return }
                store.send(action)
                store.state.importSources = ""
            }
            for (index, item) in items.enumerated() {
                let (provider, type) = item
                provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                    let source = data.flatMap { Self.source($0, type: type) }
                    DispatchQueue.main.async {
                        batch.receive(source, at: index)
                    }
                }
            }
            return !items.isEmpty
        }
        .background(TorrentLocationAnchor(store: store, location: location).frame(width: 0, height: 0))
        .onChange(of: store.state.pollActive, initial: true) { _, started in
            if started { store.libraryWindow.suspendIfNeeded(in: store) }
        }
        .environmentObject(location)
        .environmentObject(opens)
        .sheet(item: $location.choice, onDismiss: location.didDismiss) { choice in
            TorrentLocationSheet(store: store, location: location, choice: choice)
        }
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        .onOpenURL { url in opens.enqueue(url, in: store.state) }
        .onChange(of: canOpen, initial: true) { _, ready in
            if ready { presentPendingOpen() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { _ in
            DispatchQueue.main.async { presentPendingOpen() }
        }
    }
}
