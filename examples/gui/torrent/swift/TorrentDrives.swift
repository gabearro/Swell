import AppKit
import SwiftUI
import Combine

private typealias DriveState = SwiftUI.State

extension Notification.Name {
    static let torrentDriveWarning = Notification.Name("CpsTorrent.driveWarning")
    static let torrentManageDrives = Notification.Name("Swell.manageDrives")
}

/// Keep all filesystem access on the utility task. For removable drives use
/// the same /Volumes boundary as the storage manager, even for missing paths.
struct TorrentDrive: Identifiable, Equatable, Sendable {
    struct Capacity: Equatable, Sendable {
        var uuid: String
        var name: String
        var free: Double
        var total: Double

        static func read(_ path: String) -> Self? {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            guard let values = try? url.resourceValues(forKeys: [
                .volumeURLKey, .volumeNameKey, .volumeUUIDStringKey,
                .volumeAvailableCapacityKey, .volumeTotalCapacityKey
            ]), path == "/" || values.volume?.path == path,
                  let free = values.volumeAvailableCapacity, free >= 0,
                  let total = values.volumeTotalCapacity, total > 0 else { return nil }
            return Self(uuid: values.volumeUUIDString ?? "", name: values.volumeName ?? "",
                        free: Double(free), total: Double(total))
        }
    }

    let id: String
    let path: String
    let capacity: Capacity?
    enum IdentityIssue { case different, unconfirmed }
    let issue: IdentityIssue?
    var count = 0
    var pending = 0
    var needed = 0.0
    var waiting = [Int]()
    var incoming = 0.0
    var reserve = 0.0
    fileprivate var largestCopy = 0.0
    fileprivate var secondCopy = 0.0
    var matchedMount: String?
    var volumeID = ""

    var peak: Double { needed + reserve }

    var forecast: String? {
        var items = [String]()
        if incoming > 0 { items.append("\(formatBytes(incoming)) for completed transfers arriving here") }
        if reserve > 0 {
            items.append("Allow up to \(formatBytes(reserve)) more while moving files on this drive.")
        }
        if let capacity, reserve > 0, peak > capacity.free, needed <= capacity.free {
            items.append("A move may need \(formatBytes(peak - capacity.free)) more space.")
        }
        return items.isEmpty ? nil : items.joined(separator: "\n")
    }

    fileprivate mutating func reserveForMove(_ bytes: Double) {
        // At most one copy and one comparison can coexist. An APFS clone
        // may cost far less, but a full copy must fit on other filesystems.
        if bytes > largestCopy {
            secondCopy = largestCopy
            largestCopy = bytes
        } else {
            secondCopy = max(secondCopy, bytes)
        }
        reserve = largestCopy + secondCopy
    }

    var name: String {
        if let name = capacity?.name, !name.isEmpty { return name }
        return path == "/" ? "Startup disk" : String(path.dropFirst("/Volumes/".count))
    }

    var low: Bool {
        guard let capacity else { return false }
        // Reserve at most a GiB, and proportionally less on small volumes.
        return capacity.free - peak < min(1_073_741_824, capacity.total * 0.05)
    }

    var unavailableLabel: String {
        switch issue {
        case .different: return "Different drive"
        case .unconfirmed: return "Check drive"
        case nil: return "Drive offline"
        }
    }

    var allocation: String {
        let rows = "\(count) torrent\(count == 1 ? "" : "s")"
        if count > 0 && pending == count { return "\(rows) · Space needed unknown" }
        let amount = "\(formatBytes(needed)) to allocate"
        if pending == 0 { return "\(rows) · \(amount)" }
        return "\(rows) · At least \(amount)\n\(pending) transfer\(pending == 1 ? "" : "s") without a size estimate"
    }

    var summary: String {
        if let matchedMount { return "The original drive is now mounted at \(matchedMount)." }
        switch issue {
        case .different: return "A different drive has this name. Reconnect the original drive to continue."
        case .unconfirmed: return "Couldn’t confirm the drive’s identity. Reconnect it to try again."
        case nil: break
        }
        guard let capacity else { return "Drive unavailable" }
        if needed > capacity.free { return "\(formatBytes(needed - capacity.free)) more space needed" }
        if pending > 0 {
            if pending == count { return "Waiting for file sizes and selection details." }
            return "Up to \(formatBytes(capacity.free - needed)) free after downloads"
        }
        return "\(formatBytes(capacity.free - needed)) estimated free after downloads"
    }

    static func root(_ path: String) -> String {
        let bytes = path.utf8
        guard bytes.starts(with: "/Volumes/".utf8) else { return "/" }
        let suffix = bytes.dropFirst("/Volumes/".utf8.count)
        guard !suffix.isEmpty else { return "/" }
        if suffix.first == 47 {
            // Legacy paths sometimes have more than one slash.
            guard let name = suffix.split(separator: 47, maxSplits: 1).first else { return "/" }
            return "/Volumes/" + String(decoding: name, as: UTF8.self)
        }
        // A slash cannot occur inside a multi-byte UTF-8 code point.
        // Avoid walking or allocating the rest of a long download path.
        guard let end = suffix.firstIndex(of: 47) else { return path }
        return String(decoding: bytes[..<end], as: UTF8.self)
    }

    /// Allocated storage overlaps the verified portion of selected files.
    /// Subtract only the additional space already reserved on disk.
    static func additionalBytes(_ row: Torrent) -> Double {
        if !row.seedSource.isEmpty { return 0 }
        let wanted = max(0, row.wantedBytes)
        let remaining = min(wanted, max(0, row.wantedRemaining))
        return min(remaining, max(0, wanted - row.allocatedBytes))
    }

    static func activeIDs(_ rows: [Torrent], at path: String) -> [Int] {
        guard path.hasPrefix("/Volumes/"), root(path) == path else { return [] }
        let prefix = path + "/"
        var ids = [Int]()
        for i in rows.indices {
            guard rows[i].state != "waiting", rows[i].canPause,
                  rows[i].downloadDir == path || rows[i].downloadDir.hasPrefix(prefix) else { continue }
            ids.append(rows[i].id)
        }
        return ids
    }

    static func uuid(_ value: String) -> String {
        value.replacingOccurrences(of: "-", with: "").uppercased()
    }

    static func mountedIDs() -> [String: String] {
        let keys: Set<URLResourceKey> = [.volumeUUIDStringKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys),
                                                         options: [.skipHiddenVolumes]) ?? []
        var ids = [String: String]()
        for url in urls where url.path.hasPrefix("/Volumes/") && root(url.path) == url.path {
            if let value = try? url.resourceValues(forKeys: keys).volumeUUIDString {
                ids[url.path] = uuid(value)
            }
        }
        return ids
    }

    func request() -> String {
        let values = ["path": path, "volume": volumeID, "to": matchedMount ?? ""]
        guard let data = try? JSONEncoder().encode(values) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func scan(_ rows: [Torrent], defaultFolder: String, ejecting: Set<String> = [],
                     interrupted: [String: Set<Int>] = [:],
                     mounted: [String: String]? = [:],
                     read: (String) -> Capacity? = Capacity.read) -> [Self] {
        var index = TorrentDriveIndex()
        return index.scan(rows, defaultFolder: defaultFolder, changed: nil,
                          snapshot: .init(ejecting: ejecting, interrupted: interrupted),
                          mounted: mounted, read: read)
    }
}

/// Keep only the most recent, shared library buffer. The bridge's exact
/// transition lets us ignore activity and rates without walking every row.
/// Changes can arrive while a probe is reading a slow drive, so accumulate
/// them until the *next* probe starts.
struct TorrentDriveChanges {
    static let blockSize = 256
    private(set) var rows: [Torrent] = []
    private(set) var folder = ""
    private var changed: Set<Int>?

    mutating func update(_ next: [Torrent], defaultFolder: String) -> Bool {
        guard folder != defaultFolder || !LibraryIndex.sharesStorage(rows, next) else { return false }
        defer {
            rows = next
            folder = defaultFolder
        }
        guard folder == defaultFolder, rows.count == next.count else {
            changed = nil
            return true
        }
        let offsets: [Int]
        if let exact = LibraryRowTransition.changedOffsets(from: rows, to: next) {
            offsets = exact
        } else if next.count <= Self.blockSize {
            offsets = Array(next.indices)
        } else {
            // A replacement or skipped frame cannot be applied as a delta.
            changed = nil
            return true
        }
        guard offsets.count <= 1024 else {
            changed = nil
            return true
        }
        var refresh = false
        for i in offsets {
            let a = rows[i], b = next[i]
            let route = a.id != b.id || a.downloadDir != b.downloadDir || a.driveId != b.driveId ||
                a.completionDestination != b.completionDestination || a.seedSource != b.seedSource
            let waiting = (a.state == "waiting") != (b.state == "waiting")
            let action = a.state != b.state || a.pendingAction != b.pendingAction
            if route || waiting || (a.changingLocation && !b.changingLocation) { refresh = true }
            if route || waiting || a.spacePending != b.spacePending || a.wantedBytes != b.wantedBytes ||
                a.wantedRemaining != b.wantedRemaining || a.allocatedBytes != b.allocatedBytes ||
                (action && a.canPause != b.canPause) {
                changed?.insert(i / Self.blockSize)
            }
        }
        return refresh
    }

    mutating func take() -> Set<Int>? {
        defer { changed = [] }
        return changed
    }
}

/// Cache only library demand. Capacity, mount identity and the results of
/// Finder ejects are always re-read. Blocks make a single changed row cheap
/// while retaining exact totals and the two largest simultaneous copies.
struct TorrentDriveIndex: Sendable {
    private struct Destination: Hashable {
        let path: String
        let expected: String
    }

    private struct Route: Hashable {
        let source: Destination
        let completed: Destination?
    }

    private struct Demand: Sendable {
        var count = 0, pending = 0
        var needed = 0.0, incoming = 0.0
        var largest = 0.0, second = 0.0
        var waiting = [Int](), active = [Int]()

        mutating func add(_ row: Torrent, completing: Bool) {
            count += 1
            if row.spacePending && row.seedSource.isEmpty {
                pending += 1
            } else {
                needed += TorrentDrive.additionalBytes(row)
                if completing { incoming += max(0, row.wantedBytes) }
            }
            if completing {
                if row.wantedBytes > largest {
                    second = largest
                    largest = row.wantedBytes
                } else {
                    second = max(second, row.wantedBytes)
                }
            }
            guard !row.driveId.isEmpty else { return }
            if row.state == "waiting" { waiting.append(row.id) }
            else if row.canPause { active.append(row.id) }
        }
    }

    private var blocks = [[Route: Demand]]()
    private var count = -1
    private var folder = ""
    private(set) var rowsExamined = 0

    mutating func scan(_ rows: [Torrent], defaultFolder: String, changed: Set<Int>?,
                       snapshot: TorrentDriveProbes.Snapshot, mounted: [String: String]? = nil,
                       read: (String) -> TorrentDrive.Capacity? = TorrentDrive.Capacity.read) -> [TorrentDrive] {
        let size = TorrentDriveChanges.blockSize
        let rebuild = changed == nil || count != rows.count || folder != defaultFolder
        if rebuild {
            blocks = Array(repeating: [:], count: (rows.count + size - 1) / size)
            count = rows.count
            folder = defaultFolder
        }
        rowsExamined = 0
        var roots = [String: String]()
        var uuids = [String: String]()
        func destination(_ raw: String, _ id: String) -> Destination {
            let path: String
            if let cached = roots[raw] { path = cached }
            else {
                path = TorrentDrive.root(raw.isEmpty ? defaultFolder : raw)
                if roots.count < 64 { roots[raw] = path }
            }
            let expected: String
            if let cached = uuids[id] { expected = cached }
            else {
                expected = TorrentDrive.uuid(id)
                if uuids.count < 64 { uuids[id] = expected }
            }
            return Destination(path: path, expected: expected)
        }
        for block in blocks.indices where rebuild || changed?.contains(block) == true {
            var updated = [Route: Demand]()
            let range = (block * size)..<min(count, (block + 1) * size)
            rowsExamined += range.count
            for i in range {
                let row = rows[i]
                let source = destination(row.downloadDir, row.driveId)
                let target = row.seedSource.isEmpty && !row.completion.folder.isEmpty
                    ? destination(row.completion.folder, row.completion.driveID) : nil
                updated[Route(source: source, completed: target), default: Demand()]
                    .add(row, completing: target != nil)
            }
            blocks[block] = updated
        }

        let ejecting = snapshot.ejecting
        var mounts = [String: TorrentDrive.Capacity?]()
        var assigned = [Destination: String]()
        var drives = [String: TorrentDrive]()
        func register(_ location: Destination) -> String {
            if let id = assigned[location] { return id }
            let path = location.path, expected = location.expected
            if mounts[path] == nil { mounts[path] = .some(ejecting.contains(path) ? nil : read(path)) }
            let available = mounts[path] ?? nil
            let actual = TorrentDrive.uuid(available?.uuid ?? "")
            let matches = expected.isEmpty || actual == expected
            let stable = matches ? actual : expected
            let id = path + "|" + stable
            if drives[id] == nil {
                let issue: TorrentDrive.IdentityIssue? = matches || available == nil ? nil
                    : (actual.isEmpty ? .unconfirmed : .different)
                drives[id] = TorrentDrive(id: id, path: path, capacity: matches ? available : nil,
                                          issue: issue, volumeID: stable)
            }
            assigned[location] = id
            return id
        }
        if rows.isEmpty { _ = register(destination(defaultFolder, "")) }
        for block in blocks {
            for (route, demand) in block {
                let id = register(route.source)
                drives[id]?.count += demand.count
                drives[id]?.pending += demand.pending
                drives[id]?.needed += demand.needed
                if let completed = route.completed {
                    let target = register(completed)
                    if target == id {
                        drives[id]?.reserveForMove(demand.largest)
                        drives[id]?.reserveForMove(demand.second)
                    } else {
                        drives[target]?.count += demand.count
                        drives[target]?.pending += demand.pending
                        drives[target]?.needed += demand.incoming
                        drives[target]?.incoming += demand.incoming
                    }
                }
                let path = route.source.path
                guard !route.source.expected.isEmpty, path != "/", drives[id]?.capacity != nil else { continue }
                if !demand.waiting.isEmpty { drives[id]?.waiting.append(contentsOf: demand.waiting) }
                if let interrupted = snapshot.interrupted[path] {
                    drives[id]?.waiting.append(contentsOf: demand.active.filter(interrupted.contains))
                }
            }
        }
        for id in drives.keys where (drives[id]?.waiting.count ?? 0) > 1 {
            drives[id]?.waiting.sort()
        }
        let offline = drives.values.filter {
            $0.capacity == nil && $0.path != "/" && $0.volumeID.count == 32 &&
                $0.volumeID.allSatisfy(\.isHexDigit) && !$0.volumeID.allSatisfy({ $0 == "0" }) &&
                !ejecting.contains($0.path)
        }
        if !offline.isEmpty {
            let volumes = mounted ?? TorrentDrive.mountedIDs()
            for item in offline {
                let paths = volumes.compactMap { path, volume in
                    TorrentDrive.uuid(volume) == item.volumeID && path.hasPrefix("/Volumes/") &&
                        TorrentDrive.root(path) == path ? path : nil
                }
                // Refuse ambiguous matches, including volume clones.
                if paths.count == 1, let path = paths.first, item.path != path, !ejecting.contains(path) {
                    drives[item.id]?.matchedMount = path
                }
            }
        }
        return drives.values.sorted {
            if $0.low != $1.low { return $0.low }
            if ($0.capacity == nil) != ($1.capacity == nil) { return $0.capacity == nil }
            return $0.id < $1.id
        }
    }
}

/// A slow disk can span several ticks. If a probe stops responding, permit
/// one replacement. A blocked filesystem call cannot reliably be cancelled,
/// so never accumulate more work while both probes are outstanding.
struct TorrentDriveProbes {
    struct Snapshot: Sendable {
        let ejecting: Set<String>
        let interrupted: [String: Set<Int>]
        var generation: UInt64 = 0
        var replacement = false
    }

    private enum Phase { case idle, running, refreshRequested, awaitingDebounce, obsolete }
    private var phase = Phase.idle
    private var generation: UInt64 = 0
    private var retired: UInt64?
    private var began = 0.0
    private var ejecting = [String: Date]()
    private var interrupted = [String: Set<Int>]()

    mutating func invalidate(debounced: Bool = false) {
        guard phase != .idle else { return }
        // A stream of large replacements must not turn every discarded
        // response into another immediate full-library scan.
        if debounced && (phase == .running || phase == .awaitingDebounce) {
            phase = .awaitingDebounce
        } else {
            phase = .obsolete
        }
    }

    mutating func unmount(_ path: String, rows: [Torrent], now: Date = Date()) -> [Int] {
        // Finder sends both willUnmount and didUnmount. A cancelled eject
        // can also leave us without didMount, so expire the block on retry.
        let first = (ejecting[path] ?? .distantPast) <= now
        ejecting[path] = now.addingTimeInterval(30)
        guard first else { return [] }
        invalidate()
        let ids = TorrentDrive.activeIDs(rows, at: path)
        interrupted[path] = ids.isEmpty ? nil : Set(ids)
        return ids
    }

    mutating func mount(_ path: String) {
        invalidate()
        ejecting[path] = nil
    }

    mutating func begin(periodic: Bool = false, now: Date = Date(),
                        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Snapshot? {
        let replacement = phase != .idle
        if replacement {
            let timeout = phase == .obsolete || phase == .awaitingDebounce ? 30.0 : 90.0
            guard uptime - began >= timeout, retired == nil else {
                if phase == .awaitingDebounce { phase = .obsolete }
                if !periodic && phase == .running { phase = .refreshRequested }
                return nil
            }
            retired = generation
        }
        generation &+= 1
        began = uptime
        phase = .running
        ejecting = ejecting.filter { $0.value > now }
        return Snapshot(ejecting: Set(ejecting.keys), interrupted: interrupted,
                        generation: generation, replacement: replacement)
    }

    func isCurrent(_ snapshot: Snapshot) -> Bool {
        phase != .idle && generation == snapshot.generation
    }

    mutating func finish(_ snapshot: Snapshot? = nil) -> (publish: Bool, refresh: Bool) {
        if let snapshot, snapshot.generation != generation {
            if retired == snapshot.generation { retired = nil }
            return (false, false)
        }
        guard phase != .idle else { return (false, false) }
        defer { phase = .idle }
        if phase == .awaitingDebounce { return (false, false) }
        if phase == .obsolete { return (false, true) }
        // Consume each replug once. A later stop acknowledgement publishes
        // "waiting" for any jobs that still need the regular retry path.
        if !interrupted.isEmpty { interrupted = interrupted.filter { ejecting[$0.key] != nil } }
        return (true, phase == .refreshRequested)
    }
}

struct TorrentDriveReport: Decodable, Equatable, Sendable {
    struct Issue: Identifiable, Decodable, Equatable, Sendable {
        let id: Int
        let kind: String
        let detail: String
        let parent: String

        var title: String {
            switch kind {
            case "moved": "Matching files found"
            case "changed": "Contents changed"
            case "missing": "Files missing"
            default: "Skipped"
            }
        }
    }

    let root: String
    let ticket: Int
    let generation: Int
    let reviewTicket: Int
    let phase: String
    let message: String
    let waiting: Int
    let remounting: String
    let running: Bool
    let cancelling: Bool
    let total: Int
    let checked: Int
    let skipped: Int
    let missing: Int
    let changed: Int
    let moved: Int
    let issues: [Issue]

    var visited: Int { checked + skipped + missing + changed + moved }
    func endRequest(remount: Bool = false) -> String {
        struct End: Encodable {
            let path: String
            let ticket: Int
        }
        let value = End(path: remount ? remounting : root, ticket: remount ? generation : ticket)
        guard let data = try? JSONEncoder().encode(value) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
    var active: Bool { ["draining", "saving"].contains(phase) || !remounting.isEmpty }
    var status: String {
        switch phase {
        case "draining":
            waiting == 0 ? "Finishing file checks…" : "Waiting for \(waiting) transfer\(waiting == 1 ? "" : "s") to stop…"
        case "saving": "Saving the library and checking the drive…"
        case "ready": "Transfers paused and library saved. Eject this drive in Finder."
        case "failed": "Keep the drive connected. \(message)"
        default: ""
        }
    }

    static func decode(_ text: String) -> Self? {
        guard !text.isEmpty else { return nil }
        return try? JSONDecoder().decode(Self.self, from: Data(text.utf8))
    }
}

@MainActor
final class TorrentDriveMonitor: ObservableObject {
    typealias Scan = @Sendable ([Torrent], String, TorrentDriveProbes.Snapshot) -> [TorrentDrive]
    static let shared = TorrentDriveMonitor()
    private let scan: Scan?
    private var index = TorrentDriveIndex()
    private var changes = TorrentDriveChanges()
    private let needsRefresh = PassthroughSubject<Void, Never>()
    private var session: UInt64 = 0
    private var subscriptions = Set<AnyCancellable>()
    private weak var store: GUIStore?
    @Published private(set) var drives = [TorrentDrive]()
    @Published private(set) var report: TorrentDriveReport?

    init(scan: Scan? = nil) {
        self.scan = scan
    }

    func isCurrent(_ store: GUIStore) -> Bool {
        self.store === store && SwellStoreLifetime.active(store)
    }

    private func stop() {
        session &+= 1
        store = nil
        subscriptions.removeAll()
        probes = TorrentDriveProbes()
        changes = TorrentDriveChanges()
        index = TorrentDriveIndex()
        warned.removeAll()
        drives.removeAll()
        report = nil
    }

    func send(_ action: GUIAction, in store: GUIStore) {
        guard isCurrent(store) else { return }
        store.send(action)
    }

    func start(_ store: GUIStore) {
        guard self.store !== store, SwellStoreLifetime.active(store) else { return }
        stop()
        self.store = store
        // The previous store may disappear during a filesystem query.
        // Don't wait for that query or send its results to a new session.
        NotificationCenter.default.publisher(for: .swellStoreClosing)
            .sink { [weak self, weak store] note in
                guard let store, self?.store === store, note.object as? GUIStore === store else { return }
                self?.stop()
            }.store(in: &subscriptions)
        let events = NSWorkspace.shared.notificationCenter
        store.$state.map(\.driveReport)
            .removeDuplicates()
            .sink { [weak self] value in
                self?.report = TorrentDriveReport.decode(value)
            }.store(in: &subscriptions)
        events.publisher(for: NSWorkspace.willUnmountNotification)
            .merge(with: events.publisher(for: NSWorkspace.didUnmountNotification))
            .compactMap { ($0.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path }
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak store] in
                if let store { self?.unmount($0, store: store) }
            }.store(in: &subscriptions)
        // A cancelled eject does not generate didUnmount. Keep the write
        // barrier in place through willUnmount, even if Finder takes time.
        events.publisher(for: NSWorkspace.didUnmountNotification)
            .compactMap { ($0.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path }
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak store] path in
                guard let store, self?.isCurrent(store) == true, let report = self?.report,
                      report.root == path else { return }
                let request = report.endRequest()
                Task { [weak self, weak store] in
                    let offline = await Task.detached(priority: .utility) {
                        TorrentDrive.Capacity.read(path) == nil
                    }.value
                    guard offline, let store else { return }
                    self?.send(.library([], "drive-release", request), in: store)
                }
            }.store(in: &subscriptions)
        events.publisher(for: NSWorkspace.didMountNotification)
            .compactMap { ($0.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path }
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak store] in
                if let store { self?.mount($0, store: store) }
            }.store(in: &subscriptions)
        Timer.publish(every: 20, tolerance: 2, on: .main, in: .common).autoconnect()
            .sink { [weak self, weak store] _ in if let store { self?.refresh(store, periodic: true) } }
            .store(in: &subscriptions)
        // Consume every row transition synchronously. Debounce only I/O, so
        // intermediate changes cannot disappear between two probes.
        store.$state.sink { [weak self] state in
            guard let self, changes.update(state.torrents, defaultFolder: state.downloadDir) else { return }
            probes.invalidate(debounced: true)
            needsRefresh.send()
        }.store(in: &subscriptions)
        needsRefresh.debounce(for: .milliseconds(150), scheduler: DispatchQueue.main)
            .sink { [weak self, weak store] _ in if let store { self?.refresh(store) } }
            .store(in: &subscriptions)
        refresh(store)
    }
    private var probes = TorrentDriveProbes()
    private var warned = Set<String>()

    func unmount(_ path: String, store: GUIStore) {
        guard isCurrent(store), path.hasPrefix("/Volumes/") else { return }
        if let report, report.remounting == path {
            store.send(.library([], "drive-lost", report.endRequest(remount: true)))
        }
        let ids = probes.unmount(path, rows: store.state.torrents)
        if !ids.isEmpty { store.send(.library(ids, "unmount", path)) }
        refresh(store)
    }

    func mount(_ path: String, store: GUIStore) {
        guard isCurrent(store), path.hasPrefix("/Volumes/") else { return }
        probes.mount(path)
        refresh(store)
    }

    func refresh(_ store: GUIStore, periodic: Bool = false) {
        guard isCurrent(store), let snapshot = probes.begin(periodic: periodic) else { return }
        // A synchronous subscriber may request a scan before @Published
        // finishes assigning store.state. Use the same snapshot that
        // produced the pending block offsets.
        let rows = changes.rows
        let folder = changes.folder
        let scan = self.scan
        let session = self.session
        let prior = index
        let pending = changes.take()
        // A superseded worker consumed a set of changes we haven't seen.
        // Its replacement must start from a complete library snapshot.
        let changed = snapshot.replacement ? nil : pending
        Task { [weak self, weak store] in
            let (next, report) = await Task.detached(priority: .utility) {
                var next = prior
                let result = scan?(rows, folder, snapshot)
                    ?? next.scan(rows, defaultFolder: folder, changed: changed, snapshot: snapshot)
                return (next, result)
            }.value
            guard let self, self.session == session, let store, self.isCurrent(store) else { return }
            let applies = probes.isCurrent(snapshot)
            let result = probes.finish(snapshot)
            guard applies else { return }
            // The index contains only library data. It remains a valid
            // base even if a concurrent mount invalidated this probe.
            index = next
            defer { if result.refresh { refresh(store) } }
            guard result.publish else { return }
            if report != drives { drives = report }
            warned.formIntersection(report.filter(\.low).map(\.id))
            for drive in report where !snapshot.ejecting.contains(drive.path) {
                if drive.low && warned.insert(drive.id).inserted {
                    NotificationCenter.default.post(name: .torrentDriveWarning, object: nil, userInfo: [
                        "title": "Low space on \(drive.name)", "message": drive.summary, "path": drive.path
                    ])
                }
                if !drive.waiting.isEmpty && self.report?.root != drive.path {
                    // The bridge validates the waiting state, path and UUID
                    // again before opening any file.
                    store.send(.library(drive.waiting, "mount", drive.path))
                }
            }
        }
    }
}

/// Shared by the status popover and the drive manager. Capacity stays
/// readable even when the volume name or mount point is very long.
private struct TorrentDriveSummary: View {
    let drive: TorrentDrive
    var compact = false

    private var warning: Bool { drive.low || drive.issue != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            HStack(spacing: 6) {
                if !compact {
                    Image(systemName: drive.path == "/" ? "internaldrive" : "externaldrive")
                        .foregroundStyle(.secondary).frame(width: 17).accessibilityHidden(true)
                }
                Text(drive.name).font(compact ? .callout.weight(.semibold) : .headline)
                    .lineLimit(1).truncationMode(.middle).help(drive.path)
                Spacer(minLength: 0)
                if let capacity = drive.capacity {
                    Text(compact ? "\(formatBytes(capacity.free)) free" :
                            "\(formatBytes(capacity.free)) of \(formatBytes(capacity.total)) free")
                        .monospacedDigit().fixedSize()
                } else {
                    Text(drive.matchedMount == nil ? drive.unavailableLabel : "Drive found")
                        .foregroundStyle(.secondary).fixedSize()
                }
            }
            if let capacity = drive.capacity {
                ProgressView(value: max(0, capacity.total - capacity.free), total: capacity.total)
                    .tint(drive.low ? .orange : .accentColor)
                    .controlSize(.small).accessibilityLabel("Space used on \(drive.name)")
            }
            if drive.count > 0 {
                Text(drive.allocation).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if drive.capacity != nil {
                Text("No transfers on this drive").foregroundStyle(.secondary)
            }
            if drive.count > 0 || drive.capacity == nil {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if warning {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).accessibilityHidden(true)
                    }
                    Text(drive.summary)
                        .fontWeight(warning ? .medium : .regular)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let forecast = drive.forecast {
                Text(forecast).font(compact ? .caption : .callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DriveLoadingIndicator: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Checking available drives…").foregroundStyle(.secondary)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
}

/// The button and its sheet share one visible snapshot. Drive monitoring
/// and alerts continue independently when the library goes away.
struct TorrentDriveDisplay: Equatable {
    let drives: [TorrentDrive]
    let report: TorrentDriveReport?
}

struct TorrentDrivesButton: View {
    let store: GUIStore
    private let monitor = TorrentDriveMonitor.shared
    @DriveState private var display = TorrentDriveDisplay(drives: [], report: nil)
    @DriveState private var showing = false
    @DriveState private var managing = false

    private var label: String {
        if let status = display.report {
            if status.phase == "ready" { return "Ready to eject" }
            if status.phase == "failed" { return "Check drive" }
            if status.active { return "Preparing drive…" }
            if status.running { return "Checking \(status.visited) of \(status.total)" }
        }
        guard let first = display.drives.first else { return "Drives" }
        if first.low { return "Low space" }
        guard let capacity = first.capacity else { return first.unavailableLabel }
        if display.drives.count > 1 { return "\(display.drives.count) drives" }
        return "\(formatBytes(capacity.free)) free"
    }

    var body: some View {
        Button {
            monitor.refresh(store)
            showing = true
        } label: {
            let warning = display.drives.first.map { $0.low || $0.capacity == nil } ?? false
            let icon = Image(systemName: warning ? "exclamationmark.triangle.fill" : "externaldrive")
                .foregroundStyle(warning ? Color.orange : Color.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) { icon; Text(label) }.fixedSize()
                icon
            }
            .font(.caption)
        }
        .buttonStyle(.plain)
        .help("Download drives, storage forecasts and file checks")
        .accessibilityLabel("Download drives, \(label)")
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Download Drives").font(.headline)
                    Spacer()
                    Button("Manage…") { showManager() }
                        .accessibilityLabel("Manage download drives and check library")
                }
                if let report = display.report, !report.status.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(report.root).fontWeight(.medium).lineLimit(1)
                            .truncationMode(.middle).help(report.root)
                        Text(report.status).lineLimit(3).help(report.status)
                    }
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if display.drives.isEmpty {
                    DriveLoadingIndicator()
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(display.drives) { drive in
                                if drive.id != display.drives.first?.id { Divider() }
                                TorrentDriveSummary(drive: drive, compact: true)
                            }
                        }
                    }
                    .frame(maxHeight: 310)
                    .fixedSize(horizontal: false, vertical: true)
                    if display.drives.contains(where: { $0.count > 0 }) {
                        Text("Estimates include paused downloads and exclude space already allocated.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(16).frame(width: 336)
            .neutralInitialFocus()
        }
        .sheet(isPresented: $managing) {
            TorrentDriveManager(store: store, monitor: monitor, display: $display).neutralInitialFocus()
        }
        .onReceive(NotificationCenter.default.publisher(for: .torrentManageDrives)) { note in
            if let target = note.object as? GUIStore, target !== store { return }
            showManager()
        }
        .onReceive(monitor.$drives.combineLatest(monitor.$report)
            .filter { [weak store] _ in store?.libraryWindow.covered == false }) { drives, report in
            let next = TorrentDriveDisplay(drives: drives, report: report)
            if display != next { display = next }
        }
        .onChange(of: store.libraryWindow.covered) { _, covered in
            if !covered { display = TorrentDriveDisplay(drives: monitor.drives, report: monitor.report) }
        }
        .onAppear { monitor.start(store) }
    }

    private func showManager() {
        showing = false
        DispatchQueue.main.async {
            guard monitor.isCurrent(store), !managing, !store.state.showAddTorrent,
                  !store.state.showSettings, !store.state.showRemoveConfirm else { return }
            monitor.refresh(store)
            managing = true
        }
    }
}

struct TorrentDriveManager: View {
    let store: GUIStore
    let monitor: TorrentDriveMonitor
    @Binding var display: TorrentDriveDisplay
    @Environment(\.dismiss) private var dismiss
    @StateObject private var panels = TorrentPanels()
    @StateObject private var location = TorrentLocationFlow()
    @DriveState private var selected = Set<Int>()
    @DriveState private var confirm: Choice?

    private enum Choice: Identifiable {
        case prepare(TorrentDrive)
        case reconnect(TorrentDrive)
        case checkAll

        var id: String {
            switch self {
            case .prepare(let drive): "prepare" + drive.id
            case .reconnect(let drive): "reconnect" + drive.id
            case .checkAll: "check"
            }
        }
    }

    private var report: TorrentDriveReport? { display.report }
    private var busy: Bool { report?.active == true || report?.running == true || location.busy }

    var body: some View {
        let _ = !store.libraryWindow.covered && store.fieldChanges.changed_statusText
        let _ = !store.libraryWindow.covered && store.fieldChanges.changed_torrents
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive")
                    .font(.system(size: 24, weight: .medium)).symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor).accessibilityHidden(true)
                Text("Download Drives").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { monitor.refresh(store) } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh drive capacity and identity").accessibilityLabel("Refresh drives")
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let report, !report.root.isEmpty { preparation(report) }
                    if display.drives.isEmpty {
                        DriveLoadingIndicator()
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(display.drives) { drive in driveCard(drive) }
                            if !store.state.torrents.isEmpty {
                                Text("Estimates include paused downloads and incoming completed transfers. Moving files may temporarily require a second copy.")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    checks
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.vertical, 16)
            }
            Divider()
            HStack(spacing: 12) {
                Text(store.state.statusText)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).help(store.state.statusText)
                Spacer(minLength: 0)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).fixedSize()
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .controlSize(.regular)
        .frame(minWidth: 410, idealWidth: 640, maxWidth: .infinity,
               minHeight: 300, idealHeight: store.state.torrents.isEmpty ? 330 : 540, maxHeight: .infinity)
        .background(TorrentPanelAnchor(panels: panels).frame(width: 0, height: 0))
        .sheet(item: $location.choice, onDismiss: { location.didDismiss() }) { choice in
            TorrentLocationSheet(store: store, location: location, choice: choice)
        }
        .alert(item: $confirm, content: confirmation)
    }

    private func confirmation(_ choice: Choice) -> Alert {
        switch choice {
        case .prepare(let drive):
            return Alert(title: Text("Prepare “\(drive.name)” for ejection?"),
                         message: Text("Swell will pause transfers using this drive, finish pending work and save the library. Wait for confirmation before ejecting in Finder. Transfers stay paused after reconnection."),
                         primaryButton: .default(Text("Prepare Drive")) {
                             guard monitor.drives.contains(where: {
                                 $0.id == drive.id && $0.capacity != nil
                             }) else { return }
                             monitor.send(.library([], "drive-prepare", drive.request()), in: store)
                         }, secondaryButton: .cancel())
        case .reconnect(let drive):
            return Alert(title: Text("Reconnect “\(drive.name)”?"),
                         message: Text("The drive ID matches \(drive.matchedMount ?? ""). Swell will check existing files, update matching download folders and resume waiting transfers. Paused transfers stay paused."),
                         primaryButton: .default(Text("Reconnect")) {
                             guard monitor.drives.contains(where: {
                                 $0.id == drive.id && $0.matchedMount == drive.matchedMount
                             }) else { return }
                             monitor.send(.library([], "drive-remount", drive.request()), in: store)
                         }, secondaryButton: .cancel())
        case .checkAll:
            return Alert(title: Text("Pause transfers and check files?"),
                         message: Text("Swell will check files against their torrent data without changing them. This can take time. Transfers stay paused until you resume them."),
                         primaryButton: .default(Text("Pause and Check")) { runCheck(pause: true) },
                         secondaryButton: .cancel())
        }
    }

    private func preparation(_ report: TorrentDriveReport) -> some View {
        HStack(spacing: 12) {
            if report.active {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: report.phase == "ready" ? "eject.circle.fill" : "exclamationmark.triangle")
                    .foregroundStyle(report.phase == "ready" ? Color.green : .orange).font(.title2)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(report.root).font(.headline).lineLimit(2).truncationMode(.middle).help(report.root)
                Text(report.status).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(report.active ? "Cancel" : "Allow Writes") {
                monitor.send(.library([], "drive-release", report.endRequest()), in: store)
            }
            .fixedSize().help("Allow new writes while keeping paused transfers stopped")
        }
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }

    private func driveCard(_ drive: TorrentDrive) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TorrentDriveSummary(drive: drive)
            if drive.matchedMount != nil {
                Button("Reconnect Drive…") { confirm = .reconnect(drive) }
                    .disabled(busy || report?.root == drive.path)
            } else if drive.path != "/" && drive.capacity != nil && report?.root != drive.path {
                Button { confirm = .prepare(drive) } label: {
                    Label("Prepare Drive for Ejection…", systemImage: "eject")
                }
                .disabled(report?.active == true || report?.root.isEmpty == false)
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
    }

    private var checks: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Library Integrity").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if let report, !report.running, report.total > 0 {
                    Button("Clear Results") {
                        selected.removeAll()
                        monitor.send(.library([], "drive-clear", String(report.reviewTicket)), in: store)
                    }
                    .controlSize(.small).fixedSize()
                }
            }
            if store.state.torrents.isEmpty && report?.running != true {
                Text("Add a transfer to check its files or locate missing content.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Swell checks files against verified pieces and looks for missing files in known folders on the same drive. Checks leave files untouched.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let report, report.running {
                    HStack(spacing: 10) {
                        ProgressView(value: Double(report.visited), total: Double(max(1, report.total)))
                            .accessibilityLabel("Library check progress")
                        Text("\(report.visited) of \(report.total)").monospacedDigit().fixedSize()
                        Button(report.cancelling ? "Cancelling…" : "Cancel Check") {
                            monitor.send(.library([], "drive-cancel", String(report.reviewTicket)), in: store)
                        }
                        .fixedSize().disabled(report.cancelling)
                    }
                } else {
                    HStack {
                        Button("Check Inactive Transfers") { runCheck(pause: false) }
                        Button("Pause and Check All…") { confirm = .checkAll }
                    }
                    .disabled(busy)
                }
            }
            if let report, report.total > 0 {
                Text("\(report.checked) verified · \(report.missing) missing · \(report.changed) changed · \(report.moved) found elsewhere · \(report.skipped) skipped")
                    .font(.callout).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                if !report.running && report.visited < report.total {
                    Text("Check stopped after \(report.visited) of \(report.total) transfers.")
                        .foregroundStyle(.secondary)
                }
                if !report.issues.isEmpty { findings(report) }
            }
        }
    }

    private func findings(_ report: TorrentDriveReport) -> some View {
        let rows = store.state.torrents
        let live = Dictionary(uniqueKeysWithValues: report.issues.compactMap { issue -> (Int, Torrent)? in
            // The bridge keeps the library in ascending ID order. A check
            // can finish while unrelated rows are being added or removed.
            var lower = 0, upper = rows.count
            while lower < upper {
                let mid = lower + (upper - lower) / 2
                if rows[mid].id < issue.id { lower = mid + 1 } else { upper = mid }
            }
            guard lower < rows.count, rows[lower].id == issue.id else { return nil }
            return (issue.id, rows[lower])
        })
        let eligible = report.issues.compactMap { issue -> Int? in
            guard issue.kind != "skipped", let row = live[issue.id], row.canRevise else { return nil }
            return issue.id
        }
        let choices = eligible.filter { selected.contains($0) }.compactMap { live[$0] }
        return VStack(alignment: .leading, spacing: 10) {
            if !eligible.isEmpty {
                HStack {
                    Button("Select All Issues") { selected = Set(eligible) }
                    Button("Relink Selected…") { locate(choices) }.disabled(choices.isEmpty)
                    Spacer(minLength: 0)
                    Text("\(choices.count) selected").font(.callout).fixedSize().foregroundStyle(.secondary)
                }
                .disabled(busy)
            }
            if report.visited - report.checked > report.issues.count {
                Text("Showing \(report.issues.count) issues, with missing and changed files first.").font(.caption)
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(report.issues) { issue in
                    if let row = live[issue.id] {
                        Divider()
                        finding(issue, row: row)
                    }
                }
            }
        }
    }

    private func finding(_ issue: TorrentDriveReport.Issue, row: Torrent) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if issue.kind == "skipped" {
                    Image(systemName: "minus.circle").foregroundStyle(.secondary)
                        .accessibilityLabel("Skipped")
                } else {
                    Toggle(isOn: selectedBinding(row.id)) { Text("Select \(row.name)") }
                        .toggleStyle(.checkbox).labelsHidden().disabled(busy || !row.canRevise)
                }
            }
            .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.name)
                Text(issue.detail.isEmpty ? issue.title : issue.detail)
                    .foregroundStyle(.secondary).lineLimit(3).truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true).help(issue.detail)
                if !issue.parent.isEmpty {
                    Text(issue.parent).font(.caption).lineLimit(2).truncationMode(.middle)
                        .textSelection(.enabled).help(issue.parent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !issue.parent.isEmpty {
                Button("Review…") {
                    location.review([row], parent: URL(fileURLWithPath: issue.parent, isDirectory: true), in: store)
                }
                .disabled(busy || !row.canRevise).controlSize(.small).fixedSize()
                .accessibilityLabel("Review files for \(row.name)")
            }
        }
        .font(.callout).padding(.vertical, 8)
    }

    private func selectedBinding(_ id: Int) -> Binding<Bool> {
        Binding(get: { selected.contains(id) }, set: { enabled in
            if enabled { selected.insert(id) } else { selected.remove(id) }
        })
    }

    private func runCheck(pause: Bool) {
        selected.removeAll()
        monitor.send(.library([], "drive-check", pause ? "pause" : ""), in: store)
    }

    private func locate(_ rows: [Torrent]) {
        guard !rows.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = "Relink Existing Files"
        panel.message = "Choose the folder containing the selected torrent folders or read-only originals. Swell will verify each transfer before updating its location."
        panel.prompt = "Review"
        panels.present(panel) { url in
            guard monitor.isCurrent(store) else { return }
            location.review(rows, parent: url, in: store)
        }
    }
}
