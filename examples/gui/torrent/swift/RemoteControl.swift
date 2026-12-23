import AppKit
import Combine
import SwiftUI

// No store reference crosses to the listener. Copy-on-write snapshots keep the
// expensive filtering, queue ordering and JSON encoding off the main actor.
struct RemotePage: Sendable {
    let query, state: String
    let offset, limit: Int

    init?(_ parameters: [String: String]) {
        guard parameters.keys.allSatisfy({ ["q", "state", "offset", "limit"].contains($0) }),
              let offset = Int(parameters["offset"] ?? "0"), offset >= 0,
              let limit = Int(parameters["limit"] ?? "50"), (1...100).contains(limit) else { return nil }
        let query = parameters["q"] ?? ""
        let state = parameters["state"] ?? ""
        guard query.utf8.count <= 160, state.utf8.count <= 32 else { return nil }
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.state = state
        self.offset = offset
        self.limit = limit
    }
}

struct RemoteSnapshot: Sendable {
    let rows: [Torrent]
    let downloadRate, uploadRate: Double

    // Only the fields used for remote control. Paths, tracker URLs, peer
    // addresses, hashes, local settings, error details and file lists stay local.
    struct Row: Codable, Sendable {
        let id, position: Int
        let earlierBefore, laterBefore: Int?
        let name, state, priority, progressKind: String
        let progress, downloadRate, uploadRate, bytes: Double
        let peers: Int
        let canPause, canResume, canQueue: Bool

        init(_ value: Torrent, earlier: Int?, later: Int?) {
            earlierBefore = earlier
            laterBefore = later
            id = value.id
            position = value.queuePosition
            name = value.name.utf8.count > 768
                ? String(decoding: value.name.utf8.prefix(765), as: UTF8.self) + "…" : value.name
            state = value.state
            priority = value.queuePriority
            progressKind = value.awaitingMetadata ? "Metadata" :
                value.sidebarShowsSelection ? "Selected files" :
                value.state == "checking" ? "Verification" : value.measuringLocation ? "Moving" : "Transfer"
            progress = value.sidebarProgress.isFinite ? max(0, min(1, value.sidebarProgress)) : 0
            downloadRate = value.downloadRate
            uploadRate = value.uploadRate
            bytes = value.totalSize
            peers = value.peerCount
            canPause = value.canPause
            canResume = value.canResumeFromMenu
            canQueue = !value.changingLocation
        }
    }

    struct Page: Codable, Sendable {
        let total, matching, offset, limit: Int
        let downloadRate, uploadRate: Double
        let items: [Row]
    }

    func page(_ request: RemotePage) -> Page {
        var indices = rows.indices.filter { i in
            (request.state.isEmpty || request.state == rows[i].state) &&
                (request.query.isEmpty || rows[i].name.localizedCaseInsensitiveContains(request.query))
        }
        func precedes(_ i: Int, _ j: Int) -> Bool {
            let a = rows[i].queuePosition, b = rows[j].queuePosition
            return a == b ? rows[i].id < rows[j].id : a < b
        }
        if zip(indices.dropFirst(), indices).contains(where: { precedes($0.0, $0.1) }) {
            indices.sort(by: precedes)
        }
        // Stable insertion targets cross page boundaries. Like the Mac list,
        // hide manual ordering whenever part of the queue is filtered out.
        let canMove = indices.count == rows.count
        let items = indices.indices.dropFirst(min(request.offset, indices.count))
            .prefix(request.limit).map { index -> Row in
                let earlier = canMove && index > 0 ? rows[indices[index - 1]].id : nil
                let later = canMove && index + 1 < indices.count
                    ? (index + 2 < indices.count ? rows[indices[index + 2]].id : -1) : nil
                return Row(rows[indices[index]], earlier: earlier, later: later)
            }
        return Page(total: rows.count, matching: indices.count, offset: request.offset, limit: request.limit,
                    downloadRate: downloadRate, uploadRate: uploadRate, items: items)
    }
}

enum RemoteOperation: Sendable {
    case list(RemotePage)
    case command(RemoteCommand)
}

enum RemoteAnswer: Sendable {
    case snapshot(RemoteSnapshot, RemotePage)
    case reply(RemoteHTTP.Reply)
}

struct RemoteCommand: Decodable, Sendable {
    enum Operation: String, Decodable, Sendable {
        case pause, resume, priority, before, add
    }

    let action: Operation
    let id: Int?
    let priority: String?
    let before: Int?
    let magnet: String?
    let paused: Bool?

    // Explicit, typed allowlist. Never forward a client-provided operation,
    // file path, raw action tag, policy, or destination to the GUI bridge.
    func action(in rows: [Torrent]) -> GUIAction? {
        if action == .add {
            guard let magnet, id == nil, before == nil, priority == nil,
                  magnet.utf8.count <= 8192, magnet.lowercased().hasPrefix("magnet:?"),
                  !magnet.contains(where: \.isWhitespace), !magnet.utf8.contains(where: { $0 < 32 }),
                  let query = URLComponents(string: magnet)?.queryItems,
                  query.contains(where: Self.validTopic),
                  let data = try? JSONEncoder().encode([magnet]) else { return nil }
            let policy = (paused ?? true) ? #"{"paused":true}"# : #"{"paused":false}"#
            return .importTransfers(sources: String(decoding: data, as: UTF8.self), folder: "", policy: policy)
        }
        guard let id, id >= 0, let row = rows.first(where: { $0.id == id }),
              magnet == nil, paused == nil else { return nil }
        switch action {
        case .pause where row.canPause && priority == nil && before == nil:
            return .library([id], "pause")
        case .resume where row.canResumeFromMenu && priority == nil && before == nil:
            return .library([id], "resume")
        case .priority where !row.changingLocation && before == nil:
            guard let priority, let value = TransferPriority(rawValue: priority) else { return nil }
            return .library([id], "priority", value.rawValue)
        case .before where !row.changingLocation && priority == nil:
            guard let before, before != id,
                  before == -1 || rows.contains(where: { $0.id == before }) else { return nil }
            return .library([id], "before", String(before))
        default: return nil
        }
    }

    private static func validTopic(_ item: URLQueryItem) -> Bool {
        guard item.name.lowercased() == "xt", let topic = item.value?.lowercased() else { return false }
        let v1 = "urn:btih:", v2 = "urn:btmh:1220"
        if topic.hasPrefix(v1) {
            let hash = topic.dropFirst(v1.count)
            if hash.utf8.count == 32 { return hash.utf8.allSatisfy { 97...122 ~= $0 || 50...55 ~= $0 } }
            return hash.utf8.count == 40 && hash.allSatisfy(\.isHexDigit)
        }
        let hash = topic.dropFirst(v2.count)
        return topic.hasPrefix(v2) && hash.utf8.count == 64 && hash.allSatisfy(\.isHexDigit)
    }
}

@MainActor
enum RemoteActions {
    static func handle(_ input: RemoteOperation, in store: GUIStore) -> RemoteAnswer {
        let state = store.state
        guard state.pollActive else { return .reply(.error(503, "The transfer service is unavailable.")) }
        switch input {
        case .list(let page):
            return .snapshot(RemoteSnapshot(rows: state.torrents, downloadRate: state.statusDownRate,
                                            uploadRate: state.statusUpRate), page)
        case .command(let command):
            guard let action = command.action(in: state.torrents) else {
                return .reply(.error(422, command.action == .add ? "Enter a BitTorrent magnet link." :
                                     "This action is unavailable. Refresh the list and try again."))
            }
            if command.action != .add {
                store.send(action)
                return .reply(.message(202, "Command sent."))
            }
            // Use the batch-import route so a draft Add sheet, the selected
            // torrent, current tab and pending removal target are undisturbed.
            store.state.importResult = ""
            store.send(action)
            store.state.importSources = ""
            store.state.importFolder = ""
            store.state.importPolicy = ""
            guard let receipt = try? SourceReceipt(store.state.importResult, count: 1) else {
                return .reply(.error(503, "Could not confirm the import. Check the Mac before retrying."))
            }
            guard let result = receipt.results(savedThrough: store.state.importSavedRevision)?.first else {
                return .reply(.message(202, "Import received. The Mac is saving the library."))
            }
            if result == "duplicate" { return .reply(.message(200, "Already in the library.")) }
            if result == "accepted" { return .reply(.message(201, "Magnet added.")) }
            return .reply(.error(422, "Could not add the magnet. Check the link and the Mac's download folder."))
        }
    }
}

@MainActor
final class RemoteControl: ObservableObject {
    static let shared = RemoteControl()
    @Published private(set) var endpoint: URL?
    @Published private(set) var running = false
    @Published private(set) var status = ""
    private var listener: RemoteListener?
    private var generation = UUID()
    private var key: String?
    private var copiedAt: Int?
    private var clearTask: Task<Void, Never>?

    private var termination: AnyCancellable?

    private init() {
        termination = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.stop() }
    }

    func start(_ store: GUIStore) {
        guard !running else { return }
        let epoch = UUID()
        generation = epoch
        running = true
        status = "Starting local server…"
        let server = RemoteListener { [weak self, weak store] operation in
            guard let self, self.generation == epoch, let store else {
                return .reply(.error(503, "Remote control has stopped."))
            }
            return RemoteActions.handle(operation, in: store)
        }
        listener = server
        server.start { [weak self] access in
            guard let self, self.generation == epoch else { return }
            guard let access else {
                self.stop()
                self.status = "Could not start the local server. Try enabling it again."
                return
            }
            self.key = access.key
            self.endpoint = access.url
            self.status = "Open this address and paste the session key."
        }
    }

    func stop() {
        generation = UUID()
        listener?.stop()
        listener = nil
        running = false
        key = nil
        endpoint = nil
        status = ""
        clearTask?.cancel()
        clearClipboard()
    }

    func copyKey() {
        guard let key else { return }
        let clipboard = NSPasteboard.general
        clipboard.prepareForNewContents(with: .currentHostOnly)
        clipboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        clipboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        guard clipboard.setString(key, forType: .string) else {
            status = "Could not copy the session key. Try again."
            return
        }
        copiedAt = clipboard.changeCount
        status = "Key copied. The clipboard clears in 60 seconds."
        clearTask?.cancel()
        clearTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            self?.clearClipboard()
            self?.status = "Copy the key again to connect a new browser."
        }
    }

    private func clearClipboard() {
        if let copiedAt, NSPasteboard.general.changeCount == copiedAt {
            NSPasteboard.general.clearContents()
        }
        copiedAt = nil
    }
}

struct RemoteSettingsSection: View {
    let store: GUIStore
    @ObservedObject private var remote = RemoteControl.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("REMOTE CONTROL").font(.system(size: 10, weight: .bold))
                .tracking(0.8).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 9) {
                Toggle("Control transfers in a web browser", isOn: Binding(
                    get: { remote.running },
                    set: { enabled in
                        if enabled { remote.start(store) } else { remote.stop() }
                    }))
                Text("This Mac only. Changes apply immediately. Turning this off or quitting the app ends access.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let url = remote.endpoint {
                    HStack {
                        Link(url.absoluteString, destination: url)
                            .font(.system(size: 12, design: .monospaced))
                        Spacer()
                        Button("Copy key") { remote.copyKey() }
                    }
                    Text("Anyone with the key can add magnets and manage transfers. Keep it private.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !remote.status.isEmpty {
                    Text(remote.status).font(.caption).foregroundStyle(remote.running ? Color.secondary : .orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.system(size: 12))
            .toggleStyle(.checkbox)
            .padding(14).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}
