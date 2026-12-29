import AppKit
import CryptoKit
import Darwin
import SQLite3
import SwiftUI

// Only these numeric measurements and a keyed, installation-local transfer
// identifier are written. A GUIState, peer record, filename or hash is never
// a serializable member of the archive.
struct ActivityChannel: Codable, Sendable {
    var peers: Double = 0
    var active: Double = 0
    var down: Double = 0
    var up: Double = 0

    var valid: Bool { active >= 0 && active <= peers && down >= 0 && up >= 0 }
    var activeShare: Double? { peers > 0 ? 100 * active / peers : nil }
}

struct ActivityReport: Codable, Sendable {
    static let sources = ["Tracker", "DHT", "PEX", "Local discovery", "Incoming",
                          "Hole punch", "Manual", "Magnet", "Unknown"]
    static let transports = ["TCP", "uTP", "WebRTC"]
    var sources: [ActivityChannel]
    var transports: [ActivityChannel]
    var read, write, hash, lagMs: Double
    var hits, misses, attempts, successes: Double

    var valid: Bool {
        sources.count == Self.sources.count && transports.count == Self.transports.count &&
            read >= 0 && write >= 0 && hash >= 0 && lagMs >= -1 && hits >= 0 && misses >= 0 &&
            attempts >= 0 && successes >= 0 && sources.allSatisfy(\.valid) && transports.allSatisfy(\.valid)
    }

    var hitShare: Double? { hits + misses > 0 ? 100 * hits / (hits + misses) : nil }

    static func decode(_ encoded: String) -> Self? {
        guard let report = try? JSONDecoder().decode(Self.self, from: Data(encoded.utf8)),
              report.valid else { return nil }
        return report
    }
}

struct ActivityRates: Codable, Sendable {
    var down: Double
    var up: Double
    var ratio: Double?
}

struct ActivityReading: Codable, Sendable {
    var time: Int64
    var rates: ActivityRates
    var downLimit, upLimit: Double
    var cpu, residentBytes: Double?
    var report: ActivityReport?

    var downloadUsage: Double? { downLimit > 0 ? 100 * rates.down / downLimit : nil }
    var uploadUsage: Double? { upLimit > 0 ? 100 * rates.up / upLimit : nil }
}

struct ActivityFrame: Sendable {
    let point: ActivityReading
    let transfer: ActivityRates?
}

/// The graph consumes the committed sample directly. Only a selected
/// transfer needs a lookup, to account for the per-transfer retention cap.
struct ActivityCommit: Sendable {
    let frame: ActivityFrame
    let transferSince: Int64?
}

struct ActivityBatch: Sendable {
    var point: ActivityReading
    var transfers: [(String, ActivityRates)] = []

    @MainActor init(state: GUIState, now: Int64, cpu: Double?, residentBytes: Double?,
                    report: ActivityReport? = nil) {
        var received = 0.0, sent = 0.0
        for item in state.torrents {
            received += item.downloaded
            sent += item.uploaded
            guard !item.infoHash.isEmpty,
                  item.state == "downloading" || item.state == "seeding" || item.state == "selected" ||
                  item.downloadRate > 0 || item.uploadRate > 0 else { continue }
            // The engine also computes a ratio for content seeded from disk.
            let hasBasis = item.downloaded > 0 || (item.progress >= 1 && item.totalSize > 0)
                || (item.wantedBytes > 0 && item.wantedProgress >= 1 && item.wantedRemaining == 0)
            transfers.append((item.infoHash, ActivityRates(down: item.downloadRate, up: item.uploadRate,
                                                           ratio: hasBasis ? item.ratio : nil)))
        }
        let caps = state.effectiveBandwidth
        let rates = ActivityRates(down: state.statusDownRate, up: state.statusUpRate,
                                  ratio: received > 0 ? sent / received : nil)
        point = ActivityReading(time: now, rates: rates, downLimit: Double(caps.downloadBps),
                                upLimit: Double(caps.uploadBps), cpu: cpu, residentBytes: residentBytes,
                                report: report ?? ActivityReport.decode(state.activitySample))
    }
}

struct ActivityProcessMeter {
    private var previous: (wall: Double, cpu: Double)?

    mutating func usage(wall: Double, cpu: Double) -> Double? {
        defer { previous = (wall, cpu) }
        guard let previous, wall > previous.wall, cpu >= previous.cpu else { return nil }
        return 100 * (cpu - previous.cpu) / (wall - previous.wall)
    }

    mutating func sample() -> (cpu: Double?, memory: Double?) {
        var time = timespec()
        var cpu: Double?
        if clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time) == 0 {
            cpu = usage(wall: ProcessInfo.processInfo.systemUptime,
                        cpu: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
        }
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let code = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return (cpu, code == KERN_SUCCESS ? Double(info.resident_size) : nil)
    }
}

/// All database operations run on one serial utility queue. Each ten-second
/// write is a complete transaction. Clear runs after outstanding writes and
/// removes the archive's random key as well as the samples.
struct LocalActivityStore: Sendable {
    enum Failure: Error { case unavailable, invalid }
    static let seconds: Int64 = 86_400
    static let interval = 10.0
    let directory: URL
    var sampleLimit = 8_640
    var transferLimit = 262_144
    var file: URL { directory.appendingPathComponent("History.sqlite") }

    private func checked(_ result: Int32) throws {
        if result != SQLITE_OK { throw Failure.unavailable }
    }

    private func sql(_ db: OpaquePointer, _ text: String) throws {
        try checked(sqlite3_exec(db, text, nil, nil, nil))
    }

    private func query<T>(_ db: OpaquePointer, _ text: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        try checked(sqlite3_prepare_v2(db, text, -1, &statement, nil))
        guard let statement else { throw Failure.unavailable }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    private func database<T>(create: Bool, _ work: (OpaquePointer, SymmetricKey) throws -> T) throws -> T {
        let fm = FileManager.default
        if create {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        let folder = try fm.attributesOfItem(atPath: directory.path)
        guard folder[.type] as? FileAttributeType == .typeDirectory else { throw Failure.invalid }
        if fm.fileExists(atPath: file.path) {
            let attributes = try fm.attributesOfItem(atPath: file.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw Failure.invalid }
        }
        if create, try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
            var privateDirectory = directory
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try privateDirectory.setResourceValues(attributes)
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | (create ? SQLITE_OPEN_CREATE : 0)
        // macOS may alias a parent such as /var to /private/var. Resolve
        // ancestors while still refusing a redirected archive directory or file.
        guard let parent = realpath(directory.path, nil) else { throw Failure.unavailable }
        defer { free(parent) }
        let path = String(cString: parent) + "/" + file.lastPathComponent
        let code = sqlite3_open_v2(path, &handle, flags, nil)
        defer { if let handle { sqlite3_close(handle) } }
        guard code == SQLITE_OK, let db = handle else { throw Failure.unavailable }
        try sql(db, "PRAGMA trusted_schema = OFF; PRAGMA secure_delete = ON;")
        if create {
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            try sql(db, """
                CREATE TABLE IF NOT EXISTS metadata (id INTEGER PRIMARY KEY, secret BLOB NOT NULL);
                CREATE TABLE IF NOT EXISTS readings (time INTEGER PRIMARY KEY, point BLOB NOT NULL);
                CREATE INDEX IF NOT EXISTS readingExpiry ON readings(time);
                CREATE TABLE IF NOT EXISTS transfers (
                  sequence INTEGER PRIMARY KEY, time INTEGER NOT NULL, token INTEGER NOT NULL,
                  down REAL NOT NULL, up REAL NOT NULL, ratio REAL);
                CREATE UNIQUE INDEX IF NOT EXISTS identity ON transfers(token, time);
                CREATE INDEX IF NOT EXISTS expiry ON transfers(time);
                INSERT OR IGNORE INTO metadata VALUES (1, randomblob(32));
                """)
        }
        let key = try query(db, "SELECT secret FROM metadata WHERE id = 1") { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_bytes(stmt, 0) == 32,
                  let bytes = sqlite3_column_blob(stmt, 0) else { throw Failure.invalid }
            return SymmetricKey(data: Data(bytes: bytes, count: 32))
        }
        return try work(db, key)
    }

    private func token(_ hash: String, _ key: SymmetricKey) -> Int64 {
        HMAC<SHA256>.authenticationCode(for: Data(hash.lowercased().utf8), using: key)
            .withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }
    }

    private func prune(_ db: OpaquePointer, now: Int64) throws {
        // Bound by age AND by number of rows, including after clock changes
        // and in libraries with thousands of simultaneous transfers.
        try sql(db, """
            DELETE FROM readings WHERE time <= \(now - Self.seconds) OR time > \(now);
            DELETE FROM readings WHERE time <= (
                SELECT time FROM readings ORDER BY time DESC LIMIT 1 OFFSET \(sampleLimit));
            DELETE FROM transfers WHERE time < COALESCE((SELECT MIN(time) FROM readings), \(now + 1))
                OR time > \(now);
            DELETE FROM transfers WHERE sequence <= (SELECT MAX(sequence) FROM transfers) - \(transferLimit);
            """)
    }

    private func rates(_ stmt: OpaquePointer, at offset: Int32) -> ActivityRates? {
        guard sqlite3_column_type(stmt, offset) != SQLITE_NULL else { return nil }
        let ratio = sqlite3_column_type(stmt, offset + 2) != SQLITE_NULL
            ? sqlite3_column_double(stmt, offset + 2) : nil
        return ActivityRates(down: sqlite3_column_double(stmt, offset),
                             up: sqlite3_column_double(stmt, offset + 1), ratio: ratio)
    }

    @discardableResult
    func append(_ batch: ActivityBatch, transfer: String? = nil) throws -> ActivityCommit {
        let data = try JSONEncoder().encode(batch.point)
        let time = batch.point.time
        return try database(create: true) { db, key in
            try sql(db, "BEGIN IMMEDIATE; DELETE FROM transfers WHERE time = \(time);")
            // Closing the handle also rolls back a failed transaction.
            try query(db, "INSERT OR REPLACE INTO readings VALUES (?, ?)") { stmt in
                try checked(sqlite3_bind_int64(stmt, 1, time))
                try data.withUnsafeBytes { bytes in
                    try checked(sqlite3_bind_blob(stmt, 2, bytes.baseAddress, Int32(bytes.count), nil))
                    defer { _ = sqlite3_clear_bindings(stmt) }
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.unavailable }
                }
            }
            try query(db, "INSERT OR REPLACE INTO transfers(time, token, down, up, ratio) VALUES (?,?,?,?,?)") { stmt in
                for (hash, rates) in batch.transfers.suffix(transferLimit) {
                    try checked(sqlite3_bind_int64(stmt, 1, time))
                    try checked(sqlite3_bind_int64(stmt, 2, token(hash, key)))
                    try checked(sqlite3_bind_double(stmt, 3, rates.down))
                    try checked(sqlite3_bind_double(stmt, 4, rates.up))
                    if let ratio = rates.ratio {
                        try checked(sqlite3_bind_double(stmt, 5, ratio))
                    } else {
                        try checked(sqlite3_bind_null(stmt, 5))
                    }
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.unavailable }
                    try checked(sqlite3_reset(stmt))
                }
            }
            try prune(db, now: time)
            var oldest: Int64?
            var selected: ActivityRates?
            if let transfer {
                // Both lookups use identity(token, time). Even when this
                // reading is idle, earlier observations may still survive.
                try query(db, """
                    SELECT (SELECT MIN(time) FROM transfers WHERE token = ?1), t.down, t.up, t.ratio
                    FROM readings r LEFT JOIN transfers t ON t.time = r.time AND t.token = ?1
                    WHERE r.time = ?2
                    """) { stmt in
                    try checked(sqlite3_bind_int64(stmt, 1, token(transfer, key)))
                    try checked(sqlite3_bind_int64(stmt, 2, time))
                    guard sqlite3_step(stmt) == SQLITE_ROW else { throw Failure.unavailable }
                    if sqlite3_column_type(stmt, 0) != SQLITE_NULL { oldest = sqlite3_column_int64(stmt, 0) }
                    selected = rates(stmt, at: 1)
                }
            }
            try sql(db, "COMMIT")
            return ActivityCommit(frame: ActivityFrame(point: batch.point, transfer: selected), transferSince: oldest)
        }
    }

    /// The window already holds all library measurements for this period.
    /// Switching rows needs only the matching transfer's indexed values.
    func select(_ transfer: String?, over frames: [ActivityFrame], since: Int64,
                catchUpThrough now: Int64? = nil) throws -> [ActivityFrame] {
        var points = frames
        if let now, let last = frames.last?.point.time {
            // While covered, the graph stays frozen. On reveal only new
            // points need decoding. A clock rollback discards this cache.
            let tail = try read(since: max(since, last + 1), now: now, transfer: nil)
            points.append(contentsOf: tail)
        }
        let retained = points.suffix(sampleLimit).drop(while: { $0.point.time < since })
        guard let transfer, !retained.isEmpty else {
            return retained.map { ActivityFrame(point: $0.point, transfer: nil) }
        }
        return try database(create: false) { db, key in
            try query(db, """
                SELECT time, down, up, ratio FROM transfers
                WHERE token = ? AND time >= ? ORDER BY time LIMIT \(sampleLimit)
                """) { stmt in
                try checked(sqlite3_bind_int64(stmt, 1, token(transfer, key)))
                try checked(sqlite3_bind_int64(stmt, 2, since))
                var step = sqlite3_step(stmt)
                return try retained.map { frame in
                    guard step == SQLITE_ROW || step == SQLITE_DONE else { throw Failure.unavailable }
                    let matched = step == SQLITE_ROW && sqlite3_column_int64(stmt, 0) == frame.point.time
                    let selected = matched ? rates(stmt, at: 1) : nil
                    if matched { step = sqlite3_step(stmt) }
                    return ActivityFrame(point: frame.point, transfer: selected)
                }
            }
        }
    }

    func read(since: Int64, now: Int64, transfer: String?) throws -> [ActivityFrame] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try database(create: false) { db, key in
            try prune(db, now: now)
            // Selection stays in memory. The database never receives the
            // plain transfer hash, even as a bound query parameter.
            let lookup = transfer.map { token($0, key) }
            let request = """
                SELECT r.time, r.point, t.down, t.up, t.ratio FROM readings AS r
                LEFT JOIN transfers AS t ON t.time = r.time AND t.token = ?
                WHERE r.time >= ? ORDER BY r.time LIMIT \(sampleLimit)
                """
            return try query(db, request) { stmt in
                if let lookup { try checked(sqlite3_bind_int64(stmt, 1, lookup)) }
                try checked(sqlite3_bind_int64(stmt, 2, since))
                var frames: [ActivityFrame] = []
                let decoder = JSONDecoder()
                while true {
                    let step = sqlite3_step(stmt)
                    if step == SQLITE_DONE { return frames }
                    guard step == SQLITE_ROW, (1...32_768).contains(sqlite3_column_bytes(stmt, 1)),
                          let raw = sqlite3_column_blob(stmt, 1) else { throw Failure.invalid }
                    let data = Data(bytes: raw, count: Int(sqlite3_column_bytes(stmt, 1)))
                    guard let point = try? decoder.decode(ActivityReading.self, from: data),
                          point.time == sqlite3_column_int64(stmt, 0), point.report?.valid != false else {
                        throw Failure.invalid
                    }
                    frames.append(ActivityFrame(point: point, transfer: rates(stmt, at: 2)))
                }
            }
        }
    }

    func clear() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        let folder = try fm.attributesOfItem(atPath: directory.path)
        guard folder[.type] as? FileAttributeType == .typeDirectory else { throw Failure.invalid }
        for suffix in ["-wal", "-shm", "-journal", ""] {
            let path = file.path + suffix
            guard fm.fileExists(atPath: path) else { continue }
            let attributes = try fm.attributesOfItem(atPath: path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw Failure.invalid }
            try fm.removeItem(atPath: path)
        }
    }
}

/// GUIStore dispatch is synchronous on the main actor. A separate input
/// interface lets a delayed or replaced store be exercised without ports,
/// a live transfer or an application window.
@MainActor protocol ActivitySource: AnyObject {
    var state: GUIState { get }
    func activityRequest(_ value: String)
}

extension GUIStore: ActivitySource {
    func activityRequest(_ value: String) {
        send(.library([], "activity", value))
    }
}

/// A header belongs only to the bridge. Neither the process clock nor the
/// recording generation is needed in the on-disk numeric report.
private struct ActivityStamp: Decodable {
    let session, serial: Int64

    static func decode(_ value: String) -> Self? {
        try? JSONDecoder().decode(Self.self, from: Data(value.utf8))
    }
}

@MainActor final class ActivityWindow: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = ActivityWindow(
        database: LocalActivityStore(directory: URL.applicationSupportDirectory
            .appendingPathComponent("CpsTorrent/Activity", isDirectory: true)),
        defaults: .standard)
    static let preference = "Swell.RecordActivity"
    static let pendingClear = "Swell.ActivityClearPending"

    static func start(_ store: GUIStore) {
        guard SwellStoreLifetime.active(store) else { return }
        shared.attach(store)
    }

    static func show(_ store: GUIStore) {
        guard SwellStoreLifetime.active(store) else { return }
        shared.attach(store)
        shared.present()
    }

    struct Choice: Identifiable, Equatable {
        var id: Int
        var name: String

        static let menuLimit = 50

        static func matching(_ items: [Choice], query: String) -> [Choice] {
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? items : items.filter { $0.name.localizedStandardContains(text) }
        }
    }

    private let database: LocalActivityStore
    private let defaults: UserDefaults
    private let queue: DispatchQueue
    private let writes = DispatchGroup()
    private weak var store: (any ActivitySource)?
    private var window: NSWindow?
    private var timer: Timer?
    private var meter = ActivityProcessMeter()
    private var stamp: ActivityStamp?
    private var queryID = 0
    private var generation = 0
    private var skipped = 0
    private var reading, writing, deleting: DispatchWorkItem?
    private var loadedHash: String?
    private var loadedSeconds: Int64?
    private var viewing = false
    private var obscured = false
    private var missedCommit = false
    private var clearing = false
    private var closing = false
    private var sessionStarted = false
    @Published private(set) var recording: Bool
    @Published private(set) var problem: String?
    @Published private(set) var frames: [ActivityFrame] = []
    @Published private(set) var choices: [Choice] = []
    @Published private(set) var loading = false
    @Published var seconds: Int64 = 3600 { didSet { if oldValue != seconds { reload() } } }
    @Published var transferID = -1 { didSet { if oldValue != transferID { reload() } } }

    init(database: LocalActivityStore, defaults: UserDefaults,
         queue: DispatchQueue = DispatchQueue(label: "org.cps.torrent.activity", qos: .utility)) {
        self.database = database
        self.defaults = defaults
        self.queue = queue
        recording = defaults.bool(forKey: Self.preference)
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(closingStore(_:)), name: .swellStoreClosing, object: nil)
        center.addObserver(self, selector: #selector(terminate), name: NSApplication.willTerminateNotification, object: nil)
    }

    func attach(_ source: any ActivitySource) {
        guard !closing, store !== source else { return }
        let visible = viewing
        if visible { setViewing(false) }
        endSession()
        store = source
        if defaults.bool(forKey: Self.pendingClear) { clear() }
        else if recording { begin() }
        if visible { setViewing(true) }
    }

    @objc private func closingStore(_ note: Notification) {
        if let source = note.object as? any ActivitySource, source === store { terminate() }
    }

    @objc func terminate() {
        guard !closing else { return }
        closing = true
        setViewing(false)
        // The store is already shutting down. Never send another action
        // or rewrite the user's opt-in. Let accepted transactions drain,
        // with a hard bound even when a volume is stalled. SQLite recovers
        // an interrupted transaction. A pending clear runs first on launch.
        let outstanding = writing
        endSession()
        if writes.wait(timeout: .now() + .milliseconds(200)) == .timedOut {
            // A stalled queue must never wake later and clear or overwrite
            // a new session. The durable marker still requires the clear.
            outstanding?.cancel()
            deleting?.cancel()
        }
        deleting = nil
        window?.delegate = nil
        window?.close()
        window = nil
        store = nil
    }

    private func present() {
        guard !closing else { return }
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let content = ActivityPanel(model: self).neutralInitialFocus()
        let panel = NSWindow(contentViewController: NSHostingController(rootView: content))
        panel.title = "Activity"
        panel.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        panel.isReleasedWhenClosed = false
        panel.tabbingMode = .disallowed
        panel.delegate = self
        panel.contentMinSize = NSSize(width: 650, height: 480)
        panel.setContentSize(NSSize(width: 810, height: 580))
        panel.center()
        panel.setFrameAutosaveName("Swell.Activity")
        window = panel
        setViewing(true)
        panel.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        reconcileView()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        setObscured(!window.occlusionState.contains(.visible))
    }

    func setObscured(_ hidden: Bool) {
        guard viewing, hidden != obscured else { return }
        obscured = hidden
        if hidden {
            if reading != nil {
                queryID += 1
                reading?.cancel()
                reading = nil
            }
        } else {
            reconcileView()
        }
    }

    private var selectedHash: String? {
        transferID < 0 ? nil : store?.state.torrents.first(where: { $0.id == transferID })?.infoHash
    }

    private func reconcileView() {
        // Focus changes and unrelated row edits need no database access.
        // A minimized or covered window resumes from its last visible tick.
        guard viewing, !obscured, !closing, !clearing, reading == nil else { return }
        refreshChoices()
        guard reading == nil else { return }
        let now = Int64(Date().timeIntervalSince1970)
        if loading || missedCommit || loadedSeconds != seconds || loadedHash != selectedHash ||
            (frames.last?.point.time ?? now) > now {
            reload()
        } else if let first = frames.first, first.point.time < oldest(now) {
            let since = oldest(now)
            frames = Array(frames.drop(while: { $0.point.time < since }))
        }
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        setViewing(false)
    }

    func setViewing(_ visible: Bool) {
        guard viewing != visible, !visible || !closing else { return }
        viewing = visible
        obscured = false
        if visible {
            reconcileView()
        } else {
            // Keep the lightweight timer only when explicitly opted in.
            invalidateRead()
            choices = []
            transferID = -1
        }
    }

    func setRecording(_ enabled: Bool) {
        guard !closing, recording != enabled else { return }
        recording = enabled
        defaults.set(enabled, forKey: Self.preference)
        // A toggle during deletion controls what happens after it finishes.
        guard !clearing else { return }
        if !enabled {
            if (1...2).contains(skipped) { problem = nil }
            endSession()
        } else if defaults.bool(forKey: Self.pendingClear) {
            clear()
        } else {
            begin()
        }
    }

    private func endSession() {
        generation += 1
        timer?.invalidate()
        timer = nil
        stamp = nil
        // Cancel writes still waiting behind an old read on opt-out. A
        // running transaction always finishes before the next clear.
        let wasStarted = sessionStarted
        sessionStarted = false
        if !closing && writing != nil {
            writing?.cancel()
            if viewing {
                missedCommit = true
                loadedSeconds = nil
            }
        }
        writing = nil
        if !closing && wasStarted { store?.activityRequest("stop") }
    }

    private func begin() {
        guard let store, recording, !closing, !clearing, !sessionStarted else { return }
        let current = generation
        sessionStarted = true
        skipped = 0
        problem = nil
        store.activityRequest("start")
        guard current == generation, !closing else { return }
        guard let first = ActivityStamp.decode(store.state.activitySample), first.session > 0, first.serial == 1 else {
            problem = "Couldn’t start recording. Turn it on again to retry."
            setRecording(false)
            return
        }
        stamp = first
        meter = ActivityProcessMeter()
        _ = meter.sample()
        let timer = Timer(timeInterval: LocalActivityStore.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.generation == current { self?.record() }
            }
        }
        timer.tolerance = 1
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refreshChoices() {
        let rows = store?.state.torrents ?? []
        let current = choices
        // Rates and status may change every second. Retain the picker
        // model unless a name, identity or display order actually changed.
        var index = 0
        for row in rows where !row.infoHash.isEmpty {
            guard index < current.count, row.id == current[index].id, row.name == current[index].name else {
                index = -1
                break
            }
            index += 1
        }
        if index != current.count {
            choices = rows.compactMap { $0.infoHash.isEmpty ? nil : Choice(id: $0.id, name: $0.name) }
        }
        if transferID >= 0 && !choices.contains(where: { $0.id == transferID }) { transferID = -1 }
    }

    func record(now: Int64 = Int64(Date().timeIntervalSince1970)) {
        // Skip a tick if the filesystem is still busy. Never accumulate an
        // unbounded queue of old library snapshots or fill a gap with zeros.
        guard let store, let previous = stamp, recording, !clearing, !closing, writing == nil else { return }
        let current = generation
        store.activityRequest("sample")
        guard current == generation, !closing else { return }
        let wire = store.state.activitySample
        guard let next = ActivityStamp.decode(wire), next.session == previous.session,
              next.serial > previous.serial, let report = ActivityReport.decode(wire) else {
            // The serial is scoped to one opt-in session. Replaying a stale
            // message would count successes and cache lookups twice.
            skipped += 1
            if skipped < 3 {
                problem = "Skipped a delayed activity update. Recording will retry automatically."
            } else {
                problem = "Couldn’t read recent activity. Turn on recording again to retry."
                setRecording(false)
            }
            return
        }
        skipped = 0
        if problem != nil { problem = nil }
        stamp = next
        let process = meter.sample()
        let batch = ActivityBatch(state: store.state, now: now, cpu: process.cpu,
                                  residentBytes: process.memory, report: report)
        let request = queryID
        let hash = viewing && !obscured ? selectedHash : nil
        let work = DispatchWorkItem { @Sendable [weak self, database] in
            let commit = try? database.append(batch, transfer: hash)
            DispatchQueue.main.async { [weak self] in
                guard let self, current == generation, !closing else { return }
                writing = nil
                guard let commit else {
                    problem = "Couldn’t save local activity. Check available disk space or clear the history and try again."
                    setRecording(false)
                    return
                }
                guard viewing else { return }
                // A later query is already queued behind this write and
                // will include it. Never apply the old selection to it.
                guard obscured || (queryID == request && reading == nil) else { return }
                guard !obscured, !missedCommit, loadedSeconds == seconds, hash == loadedHash,
                      selectedHash == hash else {
                    if let last = frames.last?.point.time, commit.frame.point.time <= last { loadedSeconds = nil }
                    // Losing the selected transfer can itself start a new
                    // query. Mark the pending sample before reconciling it.
                    missedCommit = true
                    if !obscured {
                        refreshChoices()
                        if queryID == request { reload() }
                    }
                    return
                }
                showCommit(commit)
                refreshChoices()
            }
        }
        writing = work
        queue.async(group: writes, execute: work)
    }

    func clear() {
        guard !closing, !clearing else { return }
        // Keep this marker until successful deletion is acknowledged. A
        // quit or crash during deletion must never reveal old measurements.
        defaults.set(true, forKey: Self.pendingClear)
        clearing = true
        invalidateRead()
        endSession()
        problem = nil
        let work = DispatchWorkItem { @Sendable [weak self, database] in
            let cleared = (try? database.clear()) != nil
            DispatchQueue.main.async { [weak self] in
                guard let self, !closing else { return }
                deleting = nil
                clearing = false
                loading = false
                if cleared {
                    defaults.removeObject(forKey: Self.pendingClear)
                    if recording { begin() }
                } else {
                    problem = "Couldn’t remove the local activity file. Check its permissions and try again."
                    setRecording(false)
                }
            }
        }
        deleting = work
        queue.async(group: writes, execute: work)
    }

    private func oldest(_ now: Int64) -> Int64 {
        max(now - seconds, now - LocalActivityStore.seconds + 1)
    }

    private func showCommit(_ commit: ActivityCommit) {
        let stamp = commit.frame.point.time
        let cutoff = oldest(Int64(Date().timeIntervalSince1970))
        guard stamp >= cutoff else {
            loadedSeconds = nil
            reload()
            return
        }
        // Replace a repeated timestamp. A backwards wall-clock change also
        // invalidates all later readings, just as in the SQLite transaction.
        var end = frames.endIndex
        while end > 0 && frames[end - 1].point.time >= stamp { end -= 1 }
        var start = max(0, end + 1 - database.sampleLimit)
        while start < end && frames[start].point.time < cutoff { start += 1 }
        var updated: [ActivityFrame] = []
        updated.reserveCapacity(end + 1 - start)
        if loadedHash != nil {
            // The archive may expire old transfer observations sooner
            // than library readings when many transfers are running.
            let first = commit.transferSince ?? stamp
            while start < end && frames[start].point.time < first {
                updated.append(ActivityFrame(point: frames[start].point, transfer: nil))
                start += 1
            }
        }
        updated.append(contentsOf: frames[start..<end])
        updated.append(commit.frame)
        frames = updated
    }

    private func invalidateRead() {
        queryID += 1
        reading?.cancel()
        reading = nil
        loadedSeconds = nil
        loadedHash = nil
        missedCommit = false
        frames = []
        loading = clearing
    }

    private func reload() {
        guard viewing, !obscured, !closing, !clearing, !defaults.bool(forKey: Self.pendingClear) else { return }
        queryID += 1
        reading?.cancel()
        let request = queryID
        let now = Int64(Date().timeIntervalSince1970)
        let since = oldest(now)
        let hash = selectedHash
        // Keep numeric points across a transfer switch or a narrower
        // range. An outstanding transaction may still replace the tail.
        let reuse = writing == nil && (loadedSeconds ?? 0) >= seconds
            && (frames.last?.point.time ?? now) <= now
        let previous = reuse ? frames : []
        let catchUp = missedCommit ? now : nil
        if !loading { loading = true }
        let work = DispatchWorkItem { @Sendable [weak self, database] in
            let loaded = try? previous.isEmpty
                ? database.read(since: since, now: now, transfer: hash)
                : database.select(hash, over: previous, since: since, catchUpThrough: catchUp)
            DispatchQueue.main.async { [weak self] in
                guard let self, queryID == request, viewing, !closing else { return }
                reading = nil
                loading = false
                guard let loaded else {
                    invalidateRead()
                    problem = "Couldn’t read local activity. Clear the history to start a new archive."
                    return
                }
                loadedHash = hash
                loadedSeconds = seconds
                missedCommit = false
                frames = loaded
            }
        }
        reading = work
        queue.async(execute: work)
    }
}

enum ActivityMeasure: String, CaseIterable {
    case traffic = "Transfer rates"
    case ratio = "Share ratio"
    case usage = "Bandwidth utilization"
    case sources = "Discovery sources"
    case transports = "Peer transports"
    case punches = "Hole punching"
    case disk = "Disk throughput"
    case cache = "Read cache"
    case cpu = "CPU"
    case memory = "Memory"
    case reactor = "Reactor latency"

    var selectable: Bool { self == .traffic || self == .ratio }
    var explanation: String {
        switch self {
        case .traffic: "Payload rates include HTTP seeds. Individual transfers are sampled while running."
        case .ratio: "The library ratio divides total uploads by downloads. A transfer seeded from disk uses its verified size when no bytes were downloaded."
        case .usage: "Payload rate as a share of the effective global limit at each reading. A dash means unlimited. Short bursts can exceed 100%."
        case .sources: "Each second, Swell samples peers by discovery source. Active peers exchanged payload. Longer connections contribute more observations."
        case .transports: "Combined download and upload rates per transport. Includes peer traffic only. HTTP seeds use a separate path."
        case .punches: "New attempts and confirmed connections in each interval. A connection can complete in a later interval than its attempt."
        case .disk: "Disk worker read and write throughput, plus the rate of piece hashing."
        case .cache: "Cache hits divided by hits and misses during the interval. A gap means there were no lookups."
        case .cpu: "Swell process CPU time across all threads. One fully occupied core is 100%."
        case .memory: "Resident memory used by the Swell process."
        case .reactor: "Largest delay beyond the network reactor’s one-second maintenance timer. Gaps indicate no timer reading."
        }
    }

    var labels: [String] {
        switch self {
        case .traffic, .usage: ["Download", "Upload"]
        case .ratio: ["Ratio"]
        case .sources: ["Active share"]
        case .transports: ActivityReport.transports
        case .punches: ["Attempts", "Connected"]
        case .disk: ["Read", "Write", "Hash"]
        case .cache: ["Hit rate"]
        case .cpu: ["CPU"]
        case .memory: ["Resident memory"]
        case .reactor: ["Peak delay"]
        }
    }

    func values(_ frame: ActivityFrame, individual: Bool, source: Int) -> [Double?] {
        let point = frame.point
        let rate = individual ? frame.transfer : point.rates
        let report = point.report
        switch self {
        case .traffic: return [rate?.down, rate?.up]
        case .ratio: return [rate?.ratio]
        case .usage: return [point.downloadUsage, point.uploadUsage]
        case .sources:
            guard let channels = report?.sources else { return [nil] }
            if channels.indices.contains(source) { return [channels[source].activeShare] }
            let peers = channels.reduce(0) { $0 + $1.peers }
            let active = channels.reduce(0) { $0 + $1.active }
            return [peers > 0 ? 100 * active / peers : nil]
        case .transports:
            return ActivityReport.transports.indices.map { index in
                guard let channel = report?.transports[index] else { return nil }
                return channel.down + channel.up
            }
        case .punches: return [report?.attempts, report?.successes]
        case .disk: return [report?.read, report?.write, report?.hash]
        case .cache: return [report?.hitShare]
        case .cpu: return [point.cpu]
        case .memory: return [point.residentBytes]
        case .reactor: return [report.flatMap { $0.lagMs >= 0 ? $0.lagMs : nil }]
        }
    }

    func format(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        switch self {
        case .traffic, .transports, .disk: return formatRate(value)
        case .ratio: return value.formatted(.number.precision(.fractionLength(2)))
        case .usage, .sources, .cache, .cpu: return value.formatted(.number.precision(.fractionLength(0...1))) + "%"
        case .punches: return value.formatted()
        case .memory: return formatBytes(value)
        case .reactor: return value.formatted(.number.precision(.fractionLength(0...2))) + " ms"
        }
    }
}

final class ArchiveTimeline: Sendable {
    let metric: ActivityMeasure
    let frames: [ActivityFrame]
    let end: Int64
    let seconds: Int64
    let series: [[Double?]]
    let peak: Double?

    init(_ frames: [ActivityFrame], metric: ActivityMeasure, individual: Bool,
         source: Int, now: Int64, seconds: Int64) {
        self.metric = metric
        self.frames = frames
        self.seconds = seconds
        end = max(now, frames.last?.point.time ?? now)
        var lines = [[Double?]](repeating: [], count: metric.labels.count)
        var largest: Double?
        for frame in frames {
            let values = metric.values(frame, individual: individual, source: source)
            for i in lines.indices {
                lines[i].append(values[i])
                if let value = values[i] { largest = max(largest ?? 0, value) }
            }
        }
        series = lines
        peak = largest
    }

    var ceiling: Double {
        switch metric {
        case .usage, .cache, .sources: max(100, peak ?? 0)
        default: (peak ?? 0) > 0 ? (peak ?? 0) : 1
        }
    }

    func position(_ index: Int) -> CGFloat {
        1 - CGFloat(end - frames[index].point.time) / CGFloat(seconds)
    }

    func continuous(_ index: Int) -> Bool {
        index > 0 && frames[index].point.time - frames[index - 1].point.time <= 16
    }

    struct Vertex {
        let index: Int
        let connected: Bool
    }

    /// Keep exact readings for keyboard, hover and statistics. The path
    /// needs only each column's first, last, minimum and maximum, in time
    /// order. Segment numbers prevent joining across missing readings.
    func vertices(for line: [Double?], columns: Int) -> [Vertex] {
        guard columns > 0 else { return [] }
        typealias Sample = (index: Int, segment: Int, value: Double)
        var column = -1, segment = 0, previous = -1
        var first: Sample = (0, 0, 0), low = first, high = first, last = first
        var vertices: [Vertex] = []
        vertices.reserveCapacity(min(line.count, columns * 4))
        func emit(_ sample: Sample) {
            guard vertices.last?.index != sample.index else { return }
            vertices.append(Vertex(index: sample.index, connected: previous == sample.segment))
            previous = sample.segment
        }
        func flush() {
            guard column >= 0 else { return }
            emit(first)
            if low.index < high.index { emit(low); emit(high) }
            else { emit(high); emit(low) }
            emit(last)
        }
        for (i, value) in line.enumerated() {
            guard let value else { segment += 1; continue }
            if !continuous(i) { segment += 1 }
            let x = min(columns - 1, max(0, Int(position(i) * CGFloat(columns))))
            let sample: Sample = (i, segment, value)
            if x != column {
                flush()
                column = x
                first = sample
                low = sample
                high = sample
            } else {
                if value < low.value { low = sample }
                if value > high.value { high = sample }
            }
            last = sample
        }
        flush()
        return vertices
    }

    func nearest(_ time: Int64) -> Int? {
        guard !frames.isEmpty else { return nil }
        var start = 0, last = frames.count - 1
        while start < last {
            let mid = (start + last) / 2
            if frames[mid].point.time < time { start = mid + 1 } else { last = mid }
        }
        if start > 0 && time - frames[start - 1].point.time < frames[start].point.time - time { return start - 1 }
        return start
    }

    func total(_ key: KeyPath<ActivityReport, Double>) -> Double {
        frames.reduce(0) { $0 + ($1.point.report?[keyPath: key] ?? 0) }
    }

    func channels() -> [ActivityChannel] {
        let discovery = metric == .sources
        let count = discovery ? ActivityReport.sources.count : ActivityReport.transports.count
        var totals = Array(repeating: ActivityChannel(), count: count)
        var n = 0
        for frame in frames {
            guard let report = frame.point.report else { continue }
            n += 1
            let channels = discovery ? report.sources : report.transports
            for index in channels.indices {
                totals[index].peers += channels[index].peers
                totals[index].active += channels[index].active
                totals[index].down += channels[index].down
                totals[index].up += channels[index].up
            }
        }
        if n > 0 {
            for index in totals.indices {
                totals[index].down /= Double(n)
                totals[index].up /= Double(n)
            }
        }
        return totals
    }
}

private struct ArchiveGraph: View, Equatable {
    let timeline: ArchiveTimeline
    let colors: [Color]

    // A cursor move updates the overlay and legend only. The underlying
    // immutable series and palette do not need another Canvas render.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.timeline === rhs.timeline && lhs.colors == rhs.colors
    }

    var body: some View {
        Canvas { context, size in
            let inset: CGFloat = 6.5
            let height = max(1, size.height - inset * 2)
            for i in 0...4 {
                let y = CGFloat(i) * height / 4 + inset
                var path = Path()
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                if i == 2 {
                    path.move(to: CGPoint(x: size.width / 2, y: inset))
                    path.addLine(to: CGPoint(x: size.width / 2, y: inset + height))
                }
                context.stroke(path, with: .color(.secondary.opacity(0.2)))
            }
            for (index, line) in timeline.series.enumerated() {
                var path = Path(), dots = Path()
                let columns = max(1, Int(size.width.rounded(.up)))
                for vertex in timeline.vertices(for: line, columns: columns) {
                    guard let value = line[vertex.index] else { continue }
                    let point = CGPoint(x: timeline.position(vertex.index) * size.width,
                                        y: inset + height * (1 - value / timeline.ceiling))
                    if vertex.connected {
                        path.addLine(to: point)
                    } else {
                        path.move(to: point)
                        dots.addEllipse(in: CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4))
                    }
                }
                let stroke = StrokeStyle(lineWidth: line.count > columns * 2 ? 1 : 1.8,
                                         lineCap: .round, lineJoin: .round,
                                         dash: index == 0 ? [] : index == 1 ? [6, 3] : [1, 3])
                context.stroke(path, with: .color(colors[index]), style: stroke)
                context.fill(dots, with: .color(colors[index]))
            }
        }
        .accessibilityHidden(true)
    }
}

private struct ArchiveChart: View {
    let timeline: ArchiveTimeline
    @SwiftUI.State private var chosen: Int64?
    @Environment(\.colorScheme) private var scheme

    private var colors: [Color] {
        ["downloading", "seeding", "checking"].map { transferLabelColor($0, scheme == .dark) }
    }

    private func time(_ value: Int64) -> String {
        Date(timeIntervalSince1970: Double(value)).formatted(date: .abbreviated, time: .standard)
    }

    private func move(_ index: Int, _ delta: Int) {
        let target = min(timeline.frames.count - 1, max(0, index + delta))
        chosen = target == timeline.frames.count - 1 ? nil : timeline.frames[target].point.time
    }

    @ViewBuilder var body: some View {
        if let latest = timeline.frames.indices.last {
            let index = chosen.flatMap(timeline.nearest) ?? latest
            let labels = timeline.metric.labels
            let values = timeline.series.map { timeline.metric.format($0[index]) }
            let point = timeline.frames[index].point
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 20) {
                    ForEach(labels.indices, id: \.self) { i in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Path { key in
                                    key.move(to: CGPoint(x: 0, y: 3))
                                    key.addLine(to: CGPoint(x: 20, y: 3))
                                }
                                .stroke(colors[i], style: StrokeStyle(lineWidth: 2, lineCap: .round,
                                    dash: i == 0 ? [] : i == 1 ? [6, 3] : [1, 3]))
                                .frame(width: 20, height: 6)
                                Text(labels[i]).foregroundStyle(.secondary)
                            }
                            .font(.callout)
                            Text(values[i]).font(.title3.weight(.medium))
                        }
                        // Keep adjacent keys still when the cursor moves from
                        // a short value such as 0 B/s to a three-digit rate.
                        .frame(minWidth: 96, alignment: .leading)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(time(point.time))
                        Text("Peak " + timeline.metric.format(timeline.peak))
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                axes(index)
                if timeline.metric == .usage {
                    let down = point.downLimit > 0 ? formatRate(point.downLimit) : "Unlimited"
                    let up = point.upLimit > 0 ? formatRate(point.upLimit) : "Unlimited"
                    Text("Limits at this reading · Download \(down)  ·  Upload \(up)").font(.callout)
                }
            }
            .monospacedDigit()
            .focusable()
            .onKeyPress(.leftArrow) { move(index, -1); return .handled }
            .onKeyPress(.rightArrow) { move(index, 1); return .handled }
            .onKeyPress(.escape) {
                guard chosen != nil else { return .ignored }
                chosen = nil
                return .handled
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(timeline.metric.rawValue)
            .accessibilityValue(([time(point.time)] + labels.indices.map { labels[$0] + " " + values[$0] }
                + ["Peak " + timeline.metric.format(timeline.peak)]).joined(separator: ", "))
            .accessibilityHint("Use left and right arrows to inspect readings. Escape returns to the latest.")
            .accessibilityAdjustableAction { direction in move(index, direction == .increment ? 1 : -1) }
        }
    }

    private func axes(_ index: Int) -> some View {
        let showScale = (timeline.peak ?? 0) > 0
        let midpoint = Date(timeIntervalSince1970: Double(timeline.end - timeline.seconds / 2))
        return Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                if showScale {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(timeline.metric.format(timeline.ceiling))
                        Spacer()
                        if timeline.metric != .punches || timeline.ceiling.truncatingRemainder(dividingBy: 2) == 0 {
                            Text(timeline.metric.format(timeline.ceiling / 2))
                            Spacer()
                        }
                        Text(timeline.metric.format(0))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                plot(index).frame(minHeight: 112)
            }
            GridRow {
                if showScale { Color.clear.frame(width: 0, height: 0) }
                HStack {
                    Text(time(timeline.end - timeline.seconds))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(midpoint.formatted(date: .omitted, time: .standard))
                    Text(time(timeline.end)).frame(maxWidth: .infinity, alignment: .trailing)
                }
                .lineLimit(1)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func plot(_ index: Int) -> some View {
        GeometryReader { geo in
            ArchiveGraph(timeline: timeline, colors: colors)
                .equatable()
                .overlay(alignment: .leading) {
                    let x = timeline.position(index) * geo.size.width
                    Rectangle().fill(.secondary.opacity(0.6))
                        .frame(width: 1)
                        .offset(x: max(0, min(geo.size.width - 1, x - 0.5)))
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p):
                        let offset = max(0, min(1, 1 - p.x / max(geo.size.width, 1)))
                        let stamp = timeline.end - Int64(offset * CGFloat(timeline.seconds))
                        if let target = timeline.nearest(stamp) {
                            let time = timeline.frames[target].point.time
                            if chosen != time { chosen = time }
                        }
                    case .ended: chosen = nil
                    }
                }
        }
    }
}

private struct ActivityComparison: View {
    let timeline: ArchiveTimeline

    @ViewBuilder var body: some View {
        switch timeline.metric {
        case .sources, .transports:
            let labels = timeline.metric == .sources ? ActivityReport.sources : ActivityReport.transports
            let totals = timeline.channels()
            Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow {
                    Text(timeline.metric == .sources ? "Source" : "Transport")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .gridColumnAlignment(.leading)
                    Text("Active / observed").fixedSize()
                    Text("Active share").frame(maxWidth: .infinity, alignment: .trailing)
                    Text("Mean download").frame(maxWidth: .infinity, alignment: .trailing)
                    Text("Mean upload").frame(maxWidth: .infinity, alignment: .trailing)
                }
                .fontWeight(.medium)
                .foregroundStyle(.secondary)
                ForEach(labels.indices, id: \.self) { i in
                    let channel = totals[i]
                    if channel.peers > 0 || timeline.metric == .transports {
                        GridRow {
                            Text(labels[i])
                            Text(channel.active.formatted() + " / " + channel.peers.formatted())
                                .fixedSize()
                            Text(ActivityMeasure.sources.format(channel.activeShare))
                            Text(formatRate(channel.down))
                            Text(formatRate(channel.up))
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .font(.callout.monospacedDigit())
            if timeline.metric == .sources && !totals.contains(where: { $0.peers > 0 }) {
                Text("No connected peers during this period.").foregroundStyle(.secondary)
            }
        case .punches:
            let attempts = timeline.total(\.attempts)
            let successes = timeline.total(\.successes)
            Text("During this period · \(attempts.formatted()) attempts  ·  \(successes.formatted()) connected")
                .monospacedDigit()
        case .cache:
            let hits = timeline.total(\.hits)
            let misses = timeline.total(\.misses)
            let share = timeline.metric.format(hits + misses > 0 ? hits * 100 / (hits + misses) : nil)
            Text("During this period · \(hits.formatted()) hits  ·  \(misses.formatted()) misses  ·  \(share) hit rate")
                .monospacedDigit()
        default: EmptyView()
        }
    }
}

/// A native Picker materializes every menu item even when collapsed.
/// Keep it for small libraries and defer long lists until the user asks.
private struct ArchiveTransferPicker: View, Equatable {
    let choices: [ActivityWindow.Choice]
    let selected: Int
    let choose: @MainActor @Sendable (Int) -> Void
    @SwiftUI.State private var open = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selected == rhs.selected && lhs.choices == rhs.choices
    }

    var body: some View {
        let name = selected < 0 ? "All transfers" :
            choices.first(where: { $0.id == selected })?.name ?? "All transfers"
        if choices.count <= ActivityWindow.Choice.menuLimit {
            // Explicit setters avoid the Swift 6.3 IRGen crash when SwiftUI
            // converts an actor-isolated function into a generic Binding setter.
            Picker("Transfer", selection: Binding(get: { selected }, set: { choose($0) })) {
                Text("All transfers").tag(-1)
                ForEach(choices) { choice in
                    Text(choice.name).lineLimit(1).tag(choice.id)
                }
            }
            .labelsHidden()
            .help(name)
        } else {
            Button { open = true } label: {
                HStack {
                    Text(name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            }
            .accessibilityLabel("Transfer")
            .accessibilityValue(name)
            .help(selected < 0 ? "Search transfers" : name)
            .popover(isPresented: $open) {
                ArchiveTransferSearch(choices: choices, selected: selected) { id in
                    open = false
                    choose(id)
                }
            }
        }
    }
}

private struct ArchiveTransferSearch: View {
    let choices: [ActivityWindow.Choice]
    let selected: Int
    let choose: @MainActor @Sendable (Int) -> Void
    @SwiftUI.State private var query = ""
    @FocusState private var searching: Bool

    private func option(_ id: Int, _ name: String) -> some View {
        Button { choose(id) } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").foregroundStyle(.tint)
                    .opacity(selected == id ? 1 : 0).accessibilityHidden(true)
                Text(name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityAddTraits(selected == id ? .isSelected : [])
    }

    var body: some View {
        let matches = ActivityWindow.Choice.matching(choices, query: query)
        VStack(alignment: .leading, spacing: 8) {
            TextField("Find a transfer", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searching)
                .onSubmit {
                    if !query.isEmpty, let match = matches.first { choose(match.id) }
                }
            option(-1, "All transfers")
            Divider()
            if matches.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(matches) { choice in option(choice.id, choice.name) }
                    }
                }
                .id(query)
            }
        }
        .padding(12)
        .frame(width: 350, height: 330)
        .onAppear { searching = true }
    }
}

/// Let the plot take the space left by the actual legend, explanation and
/// comparison rows. Only the longest tables need to scroll in small windows.
struct ActivityHistoryContent: View {
    let timeline: ArchiveTimeline
    let individual: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ArchiveChart(timeline: timeline)
            Text(timeline.metric.explanation).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if individual && timeline.peak == nil {
                Text("No readings for this transfer in the selected period.")
            }
            ActivityComparison(timeline: timeline)
        }
        .padding(20)
    }
}

struct ActivityPanel: View {
    @ObservedObject var model: ActivityWindow
    @SwiftUI.State private var metric = ActivityMeasure.traffic
    @SwiftUI.State private var source = -1
    @SwiftUI.State private var confirmClear = false

    private var controls: some View {
        HStack(spacing: 14) {
            Picker("Measurement", selection: $metric) {
                ForEach(ActivityMeasure.allCases, id: \.self) { metric in
                    Text(metric.rawValue).tag(metric)
                }
            }.labelsHidden().fixedSize()
            if metric.selectable {
                ArchiveTransferPicker(choices: model.choices, selected: model.transferID) { id in
                    if id != model.transferID { model.transferID = id }
                }
                .equatable()
                .frame(maxWidth: 260)
            } else if metric == .sources {
                Picker("Discovery source", selection: $source) {
                    Text("All sources").tag(-1)
                    ForEach(ActivityReport.sources.indices, id: \.self) { i in
                        Text(ActivityReport.sources[i]).tag(i)
                    }
                }.labelsHidden().fixedSize()
            }
            Spacer(minLength: 0)
            Picker("Time period", selection: $model.seconds) {
                Text("15m").tag(Int64(900))
                Text("1h").tag(Int64(3600))
                Text("6h").tag(Int64(21_600))
                Text("24h").tag(Int64(86_400))
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    @ViewBuilder private var content: some View {
        if model.loading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.frames.isEmpty, let message = model.problem {
            ContentUnavailableView("Activity unavailable", systemImage: "exclamationmark.triangle",
                                   description: Text(message))
        } else if model.frames.isEmpty {
            ContentUnavailableView {
                Label(model.recording ? "Waiting for a reading" : "No readings in this period",
                      systemImage: "chart.xyaxis.line")
            } description: {
                Text(model.recording
                     ? "Swell records every ten seconds. Choose a longer period to see earlier activity."
                     : "Turn on recording to compare transfers, peers, disk activity and system usage. Choose a longer period to see earlier activity.")
            }
        } else {
            let individual = metric.selectable && model.transferID >= 0
            let timeline = ArchiveTimeline(model.frames, metric: metric, individual: individual, source: source,
                now: Int64(Date().timeIntervalSince1970), seconds: model.seconds)
            GeometryReader { geometry in
                ScrollView {
                    ActivityHistoryContent(timeline: timeline, individual: individual)
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .topLeading)
                }
                .id("\(metric.rawValue)-\(source)-\(model.transferID)-\(model.seconds)")
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !model.loading, !model.frames.isEmpty, let message = model.problem {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .padding(10)
            }
            Divider()
            HStack(spacing: 14) {
                Toggle("Record on this Mac", isOn: Binding(
                    get: { model.recording }, set: { model.setRecording($0) }))
                    .toggleStyle(.switch).fixedSize()
                    .help("Recording continues when this window closes. Switching it off keeps previously recorded measurements. Clear History deletes them.")
                Text("Up to 24 hours of local measurements. Names, file paths and peer addresses stay out of history.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Clear History…") { confirmClear = true }
                    .disabled(model.loading)
                    .confirmationDialog("Clear all activity history?", isPresented: $confirmClear) {
                        Button("Clear History", role: .destructive) { model.clear() }
                    } message: {
                        Text("This removes saved measurements for every transfer. Your transfers and recording preference are unchanged.")
                    }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 650, minHeight: 480)
    }
}
