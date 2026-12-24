import AppKit
import SwiftUI
import Combine

private typealias DriveState = SwiftUI.State

extension Notification.Name {
    static let torrentDriveWarning = Notification.Name("CpsTorrent.driveWarning")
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

    var name: String {
        if let name = capacity?.name, !name.isEmpty { return name }
        return path == "/" ? "Startup disk" : String(path.dropFirst("/Volumes/".count))
    }

    var low: Bool {
        guard let capacity else { return false }
        // Reserve at most a GiB, and proportionally less on small volumes.
        return capacity.free - needed < min(1_073_741_824, capacity.total * 0.05)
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
        guard path.hasPrefix("/Volumes/"),
              let name = path.dropFirst("/Volumes/".count).split(separator: "/", maxSplits: 1).first
        else { return "/" }
        return "/Volumes/" + name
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
        return rows.compactMap { row in
            row.canPause && row.state != "waiting" && root(row.downloadDir) == path ? row.id : nil
        }
    }

    static func scan(_ rows: [Torrent], defaultFolder: String, ejecting: Set<String> = [],
                     interrupted: [String: Set<Int>] = [:],
                     read: (String) -> Capacity? = Capacity.read) -> [Self] {
        func uuid(_ value: String) -> String {
            value.replacingOccurrences(of: "-", with: "").uppercased()
        }
        var mounts = [String: Capacity?]()
        var drives = [String: Self]()
        func add(_ row: Torrent?) {
            let folder = row?.downloadDir ?? ""
            let path = root(folder.isEmpty ? defaultFolder : folder)
            // A missing drive is cached too, so 10,000 waiting rows perform
            // exactly one filesystem probe for their shared destination.
            if mounts[path] == nil { mounts[path] = .some(ejecting.contains(path) ? nil : read(path)) }
            let available = mounts[path] ?? nil
            let expected = uuid(row?.driveId ?? "")
            let actual = uuid(available?.uuid ?? "")
            let matches = expected.isEmpty || actual == expected
            let id = path + "|" + (matches ? actual : expected)
            if drives[id] == nil {
                let issue: IdentityIssue? = matches || available == nil ? nil
                    : (actual.isEmpty ? .unconfirmed : .different)
                drives[id] = Self(id: id, path: path, capacity: matches ? available : nil, issue: issue)
            }
            guard let row else { return }
            drives[id]?.count += 1
            if row.spacePending && row.seedSource.isEmpty {
                drives[id]?.pending += 1
            } else {
                drives[id]?.needed += additionalBytes(row)
            }
            guard available != nil, matches, path != "/" else { return }
            // A replug can precede the stop acknowledgement. Include only
            // IDs stopped for this path, still active on the matching drive.
            guard row.state == "waiting" ||
                    (!interrupted.isEmpty && interrupted[path]?.contains(row.id) == true && row.canPause) else { return }
            drives[id]?.waiting.append(row.id)
        }
        if rows.isEmpty { add(nil) } else { rows.forEach { add($0) } }
        return drives.values.sorted {
            if $0.low != $1.low { return $0.low }
            if ($0.capacity == nil) != ($1.capacity == nil) { return $0.capacity == nil }
            return $0.id < $1.id
        }
    }
}

/// One filesystem probe at a time. Only a mount change invalidates a result.
/// A slow disk can span multiple timer ticks without losing its report.
struct TorrentDriveProbes {
    struct Snapshot: Sendable {
        let ejecting: Set<String>
        let interrupted: [String: Set<Int>]
    }

    private enum Phase { case idle, running, refreshRequested, obsolete }
    private var phase = Phase.idle
    private var ejecting = [String: Date]()
    private var interrupted = [String: Set<Int>]()

    mutating func unmount(_ path: String, rows: [Torrent], now: Date = Date()) -> [Int] {
        // Finder sends both willUnmount and didUnmount. A cancelled eject
        // can also leave us without didMount, so expire the block on retry.
        let first = (ejecting[path] ?? .distantPast) <= now
        ejecting[path] = now.addingTimeInterval(30)
        guard first else { return [] }
        if phase != .idle { phase = .obsolete }
        let ids = TorrentDrive.activeIDs(rows, at: path)
        interrupted[path] = ids.isEmpty ? nil : Set(ids)
        return ids
    }

    mutating func mount(_ path: String) {
        if phase != .idle { phase = .obsolete }
        ejecting[path] = nil
    }

    mutating func begin(periodic: Bool = false, now: Date = Date()) -> Snapshot? {
        guard phase == .idle else {
            if !periodic && phase == .running { phase = .refreshRequested }
            return nil
        }
        phase = .running
        ejecting = ejecting.filter { $0.value > now }
        return Snapshot(ejecting: Set(ejecting.keys), interrupted: interrupted)
    }

    mutating func finish() -> (publish: Bool, refresh: Bool) {
        defer { phase = .idle }
        if phase == .obsolete { return (false, true) }
        // Consume each replug once. A later stop acknowledgement publishes
        // "waiting" for any jobs that still need the regular retry path.
        if !interrupted.isEmpty { interrupted = interrupted.filter { ejecting[$0.key] != nil } }
        return (true, phase == .refreshRequested)
    }
}

@MainActor
final class TorrentDriveMonitor: ObservableObject {
    static let shared = TorrentDriveMonitor()
    private var subscriptions = Set<AnyCancellable>()
    private weak var store: GUIStore?
    @Published private(set) var drives = [TorrentDrive]()
    func start(_ store: GUIStore) {
        guard self.store !== store else { return }
        self.store = store
        subscriptions.removeAll()
        // The previous store may disappear during a filesystem query.
        // Don't wait for that query or send its results to a new session.
        probes = TorrentDriveProbes()
        warned.removeAll()
        let events = NSWorkspace.shared.notificationCenter
        events.publisher(for: NSWorkspace.willUnmountNotification)
            .merge(with: events.publisher(for: NSWorkspace.didUnmountNotification))
            .compactMap { ($0.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path }
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak store] in
                if let store { self?.unmount($0, store: store) }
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
        // The explicit initial scan below already covers the current value.
        store.$state.map { ($0.torrents.count, $0.downloadDir) }
            .removeDuplicates(by: ==).dropFirst().debounce(for: .milliseconds(150), scheduler: DispatchQueue.main)
            .sink { [weak self, weak store] _ in if let store { self?.refresh(store) } }
            .store(in: &subscriptions)
        refresh(store)
    }
    private var probes = TorrentDriveProbes()
    private var warned = Set<String>()

    func unmount(_ path: String, store: GUIStore) {
        guard self.store === store, path.hasPrefix("/Volumes/") else { return }
        let ids = probes.unmount(path, rows: store.state.torrents)
        if !ids.isEmpty { store.send(.library(ids, "unmount", path)) }
        refresh(store)
    }

    func mount(_ path: String, store: GUIStore) {
        guard self.store === store, path.hasPrefix("/Volumes/") else { return }
        probes.mount(path)
        refresh(store)
    }

    func refresh(_ store: GUIStore, periodic: Bool = false) {
        guard self.store === store, let snapshot = probes.begin(periodic: periodic) else { return }
        let rows = store.state.torrents
        let folder = store.state.downloadDir
        Task { [weak self, weak store] in
            let report = await Task.detached(priority: .utility) {
                TorrentDrive.scan(rows, defaultFolder: folder, ejecting: snapshot.ejecting,
                                  interrupted: snapshot.interrupted)
            }.value
            guard let self, let store, self.store === store else { return }
            let result = probes.finish()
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
                if !drive.waiting.isEmpty {
                    // The bridge validates the waiting state, path and UUID
                    // again before opening any file.
                    store.send(.library(drive.waiting, "mount", drive.path))
                }
            }
        }
    }
}

struct TorrentDrivesButton: View {
    let store: GUIStore
    @ObservedObject private var monitor = TorrentDriveMonitor.shared
    @DriveState private var showing = false

    private var label: String {
        guard let first = monitor.drives.first else { return "Drives" }
        if first.low { return "Low space" }
        guard let capacity = first.capacity else { return first.unavailableLabel }
        if monitor.drives.count > 1 { return "\(monitor.drives.count) drives" }
        return "\(formatBytes(capacity.free)) free"
    }

    var body: some View {
        Button {
            monitor.refresh(store)
            showing = true
        } label: {
            let warning = monitor.drives.first.map { $0.low || $0.capacity == nil } ?? false
            let icon = Image(systemName: warning ? "exclamationmark.triangle.fill" : "externaldrive")
                .foregroundStyle(warning ? Color.orange : Color.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) { icon; Text(label) }.fixedSize()
                icon
            }
            .font(.caption)
        }
        .buttonStyle(.plain)
        .help("Space available for selected files")
        .accessibilityLabel("Download drives, \(label)")
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Download drives").font(.headline)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(monitor.drives) { drive in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(drive.name).fontWeight(.medium).lineLimit(1)
                                    Spacer()
                                    if let capacity = drive.capacity {
                                        Text("\(formatBytes(capacity.free)) free").monospacedDigit()
                                    }
                                }
                                if let capacity = drive.capacity {
                                    ProgressView(value: max(0, capacity.total - capacity.free), total: capacity.total)
                                        .tint(drive.low ? .orange : .accentColor)
                                        .accessibilityLabel("Space used")
                                } else {
                                    Text(drive.path).foregroundStyle(.secondary)
                                }
                                Text(drive.allocation)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(drive.summary)
                                    .foregroundStyle(drive.low || drive.issue != nil ? Color.orange : .primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .font(.callout)
                        }
                    }
                }
                .frame(maxHeight: 320)
                .fixedSize(horizontal: false, vertical: true)
                Text("Estimates include selected files in paused torrents and exclude space already allocated.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16).frame(width: 336)
        }
        .onAppear { monitor.start(store) }
    }
}
