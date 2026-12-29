import AppIntents
import AppKit
import CryptoKit
import Combine
import UserNotifications

extension Notification.Name {
    static let swellStoreClosing = Notification.Name("Swell.storeClosing")
}

/// The generated app invokes close immediately after its runtime starts
/// refusing actions. Weak identity tracking also protects delayed callbacks
/// that outlive the window, without retaining its bridge or transfer state.
@MainActor enum SwellStoreLifetime {
    private static let closed = NSHashTable<GUIStore>(options: [.weakMemory, .objectPointerPersonality])

    static func close(_ store: GUIStore) {
        guard !closed.contains(store) else { return }
        closed.add(store)
        NotificationCenter.default.post(name: .swellStoreClosing, object: store)
    }

    static func active(_ store: GUIStore) -> Bool { !closed.contains(store) }
}

/// Install the notification delegate before launch finishes. The Services
/// provider can then accept requests while the library restores its rows.
extension GUILifecycleDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard SwellNativeActions.bundled else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = SwellNativeActions.shared
        center.setNotificationCategories(SwellNotice.categories)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard SwellNativeActions.bundled, Bundle.main.object(forInfoDictionaryKey: "NSServices") != nil else { return }
        NSApp.servicesProvider = SwellNativeActions.shared
    }
}

struct SwellActionError: LocalizedError, Identifiable {
    let message: String
    var errorDescription: String? { message }
    var id: String { message }
    init(_ message: String) { self.message = message }
}

enum SwellNotice: String {
    case complete = "swell.transfer.completed"
    case stopped = "swell.transfer.stopped"
    case waiting = "swell.drive.waiting"
    case drive = "swell.drive.warning"
    case matches = "swell.search.matches"

    static let target = "swell.transfer"
    static let reveal = "swell.reveal"
    static let inspect = "swell.inspect"
    static let retry = "swell.retry"
    static let drives = "swell.drives"
    static let waitingList = "swell.waiting"
    static let results = "swell.matches"

    static var categories: Set<UNNotificationCategory> {
        func category(_ type: Self, _ choices: [(String, String)]) -> UNNotificationCategory {
            let actions = choices.map { UNNotificationAction(identifier: $0.0, title: $0.1, options: [.foreground]) }
            return UNNotificationCategory(identifier: type.rawValue, actions: actions,
                                          intentIdentifiers: [], options: [])
        }
        let details = (inspect, "Show Transfer")
        let manage = (drives, "Manage Drives")
        return [category(.complete, [(reveal, "Show in Finder"), details]),
                category(.stopped, [(retry, "Retry Transfer"), details]),
                category(.waiting, [(waitingList, "Show Waiting Transfers"), manage]),
                category(.drive, [manage]),
                category(.matches, [(results, "Show Saved Searches")])]
    }

    // IDs can be reassigned on restart. Never put a path, magnet, tracker
    // or raw info hash into a notification's persistent routing payload.
    static func identity(_ row: Torrent) -> String? {
        guard !row.infoHash.isEmpty || !row.metainfoPath.isEmpty else { return nil }
        let source = row.infoHash.isEmpty ? "file\n" + row.metainfoPath : "hash\n" + row.infoHash.lowercased()
        let key = Data((source + "\n" + row.addedDate).utf8)
        return Data(SHA256.hash(data: key)).base64EncodedString()
    }

    static func action(_ identifier: String, on row: Torrent) -> GUIAction? {
        guard row.canRevise else { return nil }
        switch identifier {
        case retry where row.state == "error": return .library([row.id], "resume")
        case reveal where !row.downloadDir.isEmpty && row.state != "waiting" &&
            (row.progress == 1 || row.state == "selected" || (row.wantedBytes > 0 && row.wantedRemaining == 0)):
            return .openInFinder(torrentId: row.id)
        default: return nil
        }
    }
}

enum SwellFinder {
    static func local(_ url: URL) -> Bool {
        url.isFileURL && (url.host?.isEmpty != false || url.host == "localhost") &&
            url.path.hasPrefix("/") && !url.path.contains("\0")
    }

    static func root(_ row: Torrent) -> URL? {
        let folder = (row.downloadDir as NSString).expandingTildeInPath
        guard folder.hasPrefix("/"), !folder.contains("\0"), !row.name.isEmpty,
              row.name != ".", row.name != "..", !row.name.contains("/"), !row.name.contains("\0")
        else { return nil }
        return URL(fileURLWithPath: folder, isDirectory: true)
            .appendingPathComponent(row.name, isDirectory: row.seedSource != "file")
    }

    static func transfer(for url: URL, rows: [Torrent]) throws -> Torrent {
        guard local(url) else { throw SwellActionError("Select a local file or folder in Finder.") }
        let selection = url.standardizedFileURL
        let path = selection.path
        let parts = Set(selection.pathComponents)
        let matches = rows.filter { row in
            if !row.metainfoPath.isEmpty {
                let source = row.metainfoPath
                if source == path || (source.hasPrefix("~") && (source as NSString).expandingTildeInPath == path) {
                    return true
                }
            }
            // Avoid resolving a URL for every root on every attached drive.
            guard parts.contains(row.name), let base = root(row)?.standardizedFileURL.path else { return false }
            return path == base || (row.seedSource != "file" && path.hasPrefix(base + "/"))
        }
        guard matches.count == 1, let row = matches.first else {
            throw SwellActionError("Choose a .torrent file or content belonging to one transfer in Swell.")
        }
        return row
    }

    /// The selection must identify existing roots without guessing from a
    /// substring or picking an arbitrary transfer with a duplicate name.
    static func location(_ urls: [URL], rows: [Torrent]) throws -> TorrentLocationPlan {
        guard let first = urls.first, urls.count <= 128, urls.allSatisfy(local) else {
            throw SwellActionError("Choose up to 128 local files or folders in Finder.")
        }
        let parent = first.deletingLastPathComponent().standardizedFileURL
        let wanted = Set(urls.map(\.lastPathComponent))
        guard wanted.count == urls.count,
              urls.allSatisfy({ $0.deletingLastPathComponent().standardizedFileURL.path == parent.path }) else {
            throw SwellActionError("Choose the original files or transfer folders in one parent folder.")
        }
        let matches = rows.filter { wanted.contains($0.name) }
        guard matches.count == urls.count, Set(matches.map(\.name)) == wanted,
              matches.allSatisfy({ $0.canRevise && [40, 64].contains($0.infoHash.utf8.count) && root($0) != nil }) else {
            throw SwellActionError("Each selected file or folder must match one available transfer by its exact name.")
        }
        return TorrentLocationPlan(rows: matches, parent: parent, relinkOnly: true)
    }

    static func magnet(_ source: String) throws -> URL {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TorrentFeed.magnetKey(text, maxBytes: 65_536) != nil, let url = URL(string: text) else {
            throw SwellActionError("Provide a BitTorrent magnet link for review.")
        }
        return url
    }
}

enum LibraryWindowDestination: String, Identifiable {
    case backup = "Back Up Library", restore = "Restore Library"
    case drives = "Manage Drives", search = "Search Torrents", add = "Add Torrent"
    var id: String { rawValue }
}

@MainActor
final class SwellNativeActions: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = SwellNativeActions()
    // Command-line probes use the same generated lifecycle delegate. Only
    // an app bundle can own a notification center or publish its Services.
    static var bundled: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier?.isEmpty == false
    }
    @Published var issue: SwellActionError?
    private weak var store: GUIStore?
    private weak var controls: TorrentLibraryControls?
    private weak var location: TorrentLocationFlow?
    private weak var opens: TorrentOpenQueue?

    private var shutdown: AnyCancellable?
    private var received = [String]()
    private var closing = false
    private let activate: () -> Void
    private let mounted: (TorrentLocationFlow) -> Bool

    init(activate: @escaping () -> Void = { TorrentDesktop.shared.openMain() },
         mounted: @escaping (TorrentLocationFlow) -> Bool = { $0.anchor?.window?.isVisible == true }) {
        self.activate = activate
        self.mounted = mounted
    }

    func connect(_ store: GUIStore, controls: TorrentLibraryControls, location: TorrentLocationFlow,
                 opens: TorrentOpenQueue) {
        guard SwellStoreLifetime.active(store) else { return }
        // Settings can outlive a hidden or replaced library window.
        if self.store !== store || self.controls !== controls { objectWillChange.send() }
        if self.store !== store {
            if self.store != nil { self.opens?.close() }
            closing = false
            issue = nil
            shutdown = NotificationCenter.default.publisher(for: .swellStoreClosing)
                .sink { [weak self, weak store] note in
                    guard let self, let store, note.object as? GUIStore === store else { return }
                    self.closing = true
                    self.opens?.close()
                    self.issue = nil
                }
        }
        self.store = store
        self.controls = controls
        self.location = location
        opens.bind(store)
        self.opens = opens
    }

    private func live(_ candidate: GUIStore) -> Bool {
        !closing && store === candidate && SwellStoreLifetime.active(candidate)
    }

    func libraryControls(for owner: GUIStore) -> TorrentLibraryControls? {
        live(owner) ? controls : nil
    }

    /// Settings and the menu bar can outlive the main window. Reopen it
    /// and revalidate the owner before presenting a sheet.
    func openInLibrary(_ destination: LibraryWindowDestination, store owner: GUIStore) {
        guard live(owner) else { return }
        run { [weak self] store in
            guard let self, store === owner else { return }
            try requireFreeWindow(store)
            switch destination {
            case .add: store.send(.showAddTorrent)
            case .drives: NotificationCenter.default.post(name: .torrentManageDrives, object: store)
            case .backup: LibraryBackup.export(store: store)
            case .restore: LibraryBackup.restore(store: store)
            case .search: controls?.showSearch = true
            }
        }
    }

    // A cold launch, a closed window or a running restoration can precede
    // onAppear. A request bound to an existing store cannot cross into a
    // different library while it waits for the window to appear.
    func ready(expected: GUIStore? = nil, controlling: Bool = false) async throws -> GUIStore {
        try Task.checkCancellation()
        var owner = expected ?? store
        guard !closing, owner.map({ live($0) }) ?? true else { throw CancellationError() }
        activate()
        if let window = location?.anchor?.window, window.isMiniaturized { window.deminiaturize(nil) }
        for _ in 0..<200 {
            try Task.checkCancellation()
            if owner == nil { owner = store }
            guard !closing, owner.map({ live($0) }) ?? true else { throw CancellationError() }
            if let store, live(store), store.state.pollActive, let location, mounted(location),
               controls != nil, opens != nil {
                if controlling { try requireFreeWindow(store) }
                return store
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw SwellActionError("Open Swell and wait for the transfer library to finish loading.")
    }

    private func requireFreeWindow(_ store: GUIStore) throws {
        guard live(store), let controls, let location, mounted(location) else { throw CancellationError() }
        guard LibraryCommandContext.canPresent(store, controls, location), !store.state.showSettings,
              location.anchor?.window?.attachedSheet == nil else {
            throw SwellActionError("Finish the open dialog in Swell and try again.")
        }
    }

    func review(_ urls: [URL]) async throws {
        let store = try await ready()
        guard live(store), opens != nil else { throw CancellationError() }
        for url in urls { enqueue(url, in: store) }
    }

    /// Search dismissal, Services and Shortcuts can all finish in the
    /// same run-loop turn. Share one review queue with Finder URL opens.
    func enqueue(_ url: URL, in store: GUIStore) {
        guard !closing, SwellStoreLifetime.active(store) else { return }
        if let current = self.store {
            guard current === store else { return }
            opens?.enqueue(url, in: store.state)
        } else {
            // Search can also be hosted without the desktop integration.
            let queue = TorrentOpenQueue()
            queue.enqueue(url, in: store.state)
            queue.presentNext(in: store)
        }
    }

    private func navigate(_ store: GUIStore, row: Torrent? = nil, waiting: Bool = false) throws {
        try requireFreeWindow(store)
        guard let controls else { throw CancellationError() }
        controls.clearFilters()
        if controls.presentation == .list { controls.presentation = .split }
        if waiting { controls.filter = .waiting }
        if let row { controls.restorePrimary(row.id, tab: .overview, store: store) }
    }

    func inspect(_ row: Torrent, in store: GUIStore) {
        guard live(store) else { return }
        let target = LibraryTransferIdentity(row)
        run { [weak self] store in
            guard let item = store.state.torrents.first(where: { target.matches($0) }) else { return }
            try self?.navigate(store, row: item)
        }
    }

    private func run(_ perform: @escaping @MainActor (GUIStore) throws -> Void) {
        let owner = store
        Task {
            do {
                let current = try await ready(expected: owner)
                guard live(current) else { return }
                try perform(current)
            } catch is CancellationError {
                return
            } catch {
                if !closing { issue = SwellActionError(error.localizedDescription) }
            }
        }
    }

    private enum Service { case add, locate, inspect }
    private func receive(_ service: Service, _ board: NSPasteboard,
                         _ error: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        guard let urls = board.readObjects(forClasses: [NSURL.self],
                                         options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty, urls.count <= 128, urls.allSatisfy(SwellFinder.local) else {
            error?.pointee = "Choose up to 128 local items in Finder."
            return
        }
        if service == .add && !urls.allSatisfy({ $0.pathExtension.lowercased() == "torrent" }) {
            error?.pointee = "Choose .torrent files to add to Swell."
            return
        }
        if service == .inspect && urls.count != 1 {
            error?.pointee = "Choose one transfer to inspect."
            return
        }
        run { [weak self] store in
            guard let self else { return }
            switch service {
            case .add:
                for url in urls { enqueue(url, in: store) }
            case .inspect:
                try navigate(store, row: SwellFinder.transfer(for: urls[0], rows: store.state.torrents))
            case .locate:
                let plan = try SwellFinder.location(urls, rows: store.state.torrents)
                try navigate(store, row: plan.choices[0].torrent)
                location?.review(plan.choices.map(\.torrent), parent: plan.choices[0].parent, in: store)
            }
        }
    }

    @objc(swellAdd:userData:error:)
    func swellAdd(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        receive(.add, board, error)
    }

    @objc(swellLocate:userData:error:)
    func swellLocate(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        receive(.locate, board, error)
    }

    @objc(swellInspect:userData:error:)
    func swellInspect(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        receive(.inspect, board, error)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let content = response.notification.request.content
        guard let type = SwellNotice(rawValue: content.categoryIdentifier),
              response.actionIdentifier != UNNotificationDismissActionIdentifier else { return }
        let key = content.userInfo[SwellNotice.target] as? String
        await handle(type, action: response.actionIdentifier, key: key, requestID: response.notification.request.identifier)
    }

    func handle(_ type: SwellNotice, action: String, key: String?, requestID: String) async {
        // Replayed callbacks for one notification must never retry twice.
        guard !closing, !received.contains(requestID) else { return }
        if received.count == 64 { received.removeFirst() }
        received.append(requestID)
        do {
            let store = try await ready()
            try requireFreeWindow(store)
            if type == .drive || (type == .waiting && action == SwellNotice.drives) || type == .matches {
                if type == .matches { DiscoverySearches.shared.showSaved() }
                else { NotificationCenter.default.post(name: .torrentManageDrives, object: store) }
                return
            }
            switch type {
            case .drive, .matches: break
            case .waiting:
                if let row = store.state.torrents.first(where: { $0.state == "waiting" }) {
                    try navigate(store, row: row, waiting: true)
                }
            case .complete, .stopped:
                guard let key, let row = store.state.torrents.first(where: { SwellNotice.identity($0) == key })
                else { return }
                try navigate(store, row: row)
                if (type == .complete && action == SwellNotice.reveal) || (type == .stopped && action == SwellNotice.retry),
                   let command = SwellNotice.action(action, on: row) { store.send(command) }
            }
        } catch is CancellationError {
            return
        } catch {
            if !closing { issue = SwellActionError(error.localizedDescription) }
        }
    }
}

// Shortcuts invoke the regular foreground store. They never open a second
// engine, read a session file or expose the names of private transfers.
struct SwellPauseIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause All Transfers"
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor func perform() async throws -> some IntentResult {
        let store = try await SwellNativeActions.shared.ready(controlling: true)
        store.send(.pauseAll)
        return .result()
    }
}

struct SwellResumeIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume All Transfers"
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor func perform() async throws -> some IntentResult {
        let store = try await SwellNativeActions.shared.ready(controlling: true)
        store.send(.resumeAll)
        return .result()
    }
}

struct SwellStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Transfer Status"
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let store = try await SwellNativeActions.shared.ready()
        let status = SwellMenuSummary(store.state).description
        return .result(value: status, dialog: "\(status)")
    }
}

enum SwellShortcutProfile: String, AppEnum {
    case automatic, unlimited, balanced, background, custom
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Bandwidth Profile"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .automatic: "Automatic", .unlimited: "Unlimited", .balanced: "Balanced",
        .background: "Background", .custom: "Custom"
    ]
}

struct SwellProfileIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Bandwidth Profile"
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Profile") var profile: SwellShortcutProfile

    @MainActor func perform() async throws -> some IntentResult {
        let store = try await SwellNativeActions.shared.ready(controlling: true)
        SwellProfiles.apply(profile.rawValue, store: store)
        return .result()
    }
}

struct SwellMagnetIntent: AppIntent {
    static let title: LocalizedStringResource = "Review Magnet Link"
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Magnet Link") var magnet: String

    @MainActor func perform() async throws -> some IntentResult {
        try await SwellNativeActions.shared.review([SwellFinder.magnet(magnet)])
        return .result()
    }
}

struct SwellAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SwellStatusIntent(), phrases: ["Get transfer status in \(.applicationName)"],
                    shortTitle: "Transfer Status", systemImageName: "arrow.up.arrow.down")
        AppShortcut(intent: SwellPauseIntent(), phrases: ["Pause transfers in \(.applicationName)"],
                    shortTitle: "Pause Transfers", systemImageName: "pause.circle")
        AppShortcut(intent: SwellResumeIntent(), phrases: ["Resume transfers in \(.applicationName)"],
                    shortTitle: "Resume Transfers", systemImageName: "play.circle")
    }
}
