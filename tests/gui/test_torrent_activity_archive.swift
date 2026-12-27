import AppKit
import SwiftUI

extension TorrentLibraryTests {
    @MainActor static func testActivityArchive() {
        do { try exerciseActivityArchive() }
        catch { preconditionFailure("Activity history failed with \(error)") }
    }

    @MainActor private static func exerciseActivityArchive() throws {
        let suite = "SwellActivityTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let fm = FileManager.default
        let temporary = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) }
        let folder = (temporary ?? fm.temporaryDirectory).appendingPathComponent(suite, isDirectory: true)
        let database = LocalActivityStore(directory: folder, sampleLimit: 3, transferLimit: 2)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: folder)
        }
        let model = ActivityWindow(database: database, defaults: defaults)
        let panel = NSHostingController(rootView: ActivityPanel(model: model))
        let size = panel.sizeThatFits(in: CGSize(width: 650, height: 480))
        precondition(size.width <= 650 && size.height <= 480)
        let initial = try database.read(since: 0, now: 1000, transfer: nil)
        precondition(!model.recording && initial.isEmpty && !fm.fileExists(atPath: folder.path))
        model.setRecording(true)
        precondition(ActivityWindow(database: database, defaults: defaults).recording)
        model.setRecording(false)
        precondition(!ActivityWindow(database: database, defaults: defaults).recording)

        var meter = ActivityProcessMeter()
        precondition(meter.usage(wall: 0, cpu: 5) == nil)
        precondition(meter.usage(wall: 2, cpu: 8) == 150)
        precondition(meter.usage(wall: 2, cpu: 15) == nil)
        precondition(meter.usage(wall: 3, cpu: 4) == nil)
        precondition((meter.sample().memory ?? 0) > 0)

        var report = ActivityReport(
            sources: Array(repeating: ActivityChannel(), count: 9),
            transports: Array(repeating: ActivityChannel(), count: 3),
            read: 2048, write: 1024, hash: 4096, lagMs: 16,
            hits: 35, misses: 5, attempts: 9, successes: 2)
        report.sources[2] = ActivityChannel(peers: 10, active: 3, down: 100, up: 15)
        report.sources[0] = ActivityChannel(peers: 20, active: 9, down: 5, up: 9)
        report.transports[0] = report.sources[0]
        report.transports[2] = report.sources[2]
        precondition(ActivityReport.decode("broken") == nil)
        var state = GUIState()
        state.activitySample = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        report.sources.removeLast()
        let invalid = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        precondition(ActivityReport.decode(invalid) == nil)
        state.bandwidthState = #"""
            {"selected":"automatic","current":"balanced","pauseUntil":0,"limitUntil":0,
             "downloadBps":2048,"uploadBps":0,"choices":[]}
            """#
        state.statusDownRate = 2560
        state.statusUpRate = 512
        let hash = String(repeating: "fa9d", count: 10)
        state.torrents = [
            Torrent(id: 5, name: "Sensitive document", infoHash: hash, state: "downloading",
                    downloadRate: 2560, uploadRate: 512, downloaded: 200, uploaded: 50,
                    ratio: 0.25, protocolPrivate: true, downloadDir: "/Volumes/Personal"),
            Torrent(id: 1, name: "Another file", infoHash: String(repeating: "b", count: 40),
                    state: "paused", downloaded: 300, uploaded: 450, ratio: 1.5)
        ]
        state.peers = [PeerInfo(address: "192.0.2.1:1234")]
        state.trackers = [TrackerInfo(url: "https://example.invalid/secret-token")]
        var batch = ActivityBatch(state: state, now: 1000, cpu: 140, residentBytes: 4096)
        precondition(batch.point.rates.ratio == 1 && batch.transfers.count == 1)
        precondition(batch.point.downloadUsage == 125 && batch.point.uploadUsage == nil)
        precondition(batch.point.report?.hitShare == 87.5)
        var selected = GUIState()
        selected.torrents = [Torrent(infoHash: hash, state: "selected", uploaded: 12, ratio: 1.5,
                                    wantedProgress: 1, wantedBytes: 8, wantedRemaining: 0)]
        let seeded = ActivityBatch(state: selected, now: 1000, cpu: nil, residentBytes: nil)
        precondition(seeded.point.rates.ratio == nil && seeded.transfers.first?.1.ratio == 1.5)
        selected.torrents[0].wantedProgress = 0.1
        let unmeasured = ActivityBatch(state: selected, now: 1000, cpu: nil, residentBytes: nil)
        precondition(unmeasured.transfers.count == 1 && unmeasured.transfers[0].1.ratio == nil)
        for t: Int64 in [1000, 1010, 1020, 1050] {
            batch.point.time = t
            try database.append(batch)
        }
        let reopened = LocalActivityStore(directory: folder, sampleLimit: 3, transferLimit: 2)
        let frames = try reopened.read(since: 0, now: 1050, transfer: hash.uppercased())
        precondition(frames.map { $0.point.time } == [1010, 1020, 1050])
        precondition(frames.map { $0.transfer?.ratio } == [nil, 0.25, 0.25])
        let unknown = try reopened.read(since: 0, now: 1050, transfer: "other")
        precondition(unknown.allSatisfy { $0.transfer == nil })
        let bytes = try Data(contentsOf: database.file)
        for secret in [hash, "Sensitive document", "/Volumes/Personal", "192.0.2.1", "secret-token"] {
            precondition(bytes.range(of: Data(secret.utf8)) == nil)
        }
        let mode = try fm.attributesOfItem(atPath: database.file.path)[.posixPermissions] as? Int
        precondition(mode == 0o600)
        let backup = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
        precondition(backup.isExcludedFromBackup == true)

        for metric in ActivityMeasure.allCases {
            let chart = ArchiveTimeline(frames, metric: metric, individual: true, source: -1,
                                        now: 1050, seconds: 100)
            precondition(chart.series.count == metric.labels.count && chart.peak != nil)
            precondition(chart.nearest(1013) == 0 && chart.nearest(1055) == 2)
            precondition(chart.continuous(1) && !chart.continuous(2))
            precondition(chart.position(2) == 1)
            precondition(metric.format(nil) == "—")
            if metric == .sources {
                precondition(chart.peak == 40)
                precondition(chart.channels()[2].activeShare == 30)
                precondition(chart.channels()[2].down == 100)
                precondition(metric.values(frames[1], individual: false, source: 2) == [30])
            }
            if metric == .transports { precondition(chart.peak == 115) }
            if metric == .ratio { precondition(chart.peak == 0.25) }
            if metric == .punches { precondition(chart.total(\.successes) == 6) }
            if metric == .reactor { precondition(chart.peak == 16) }
            if metric == .usage { precondition(chart.peak == 125) }
        }
        testActivityLayout(batch.point)
        let choices = (0...ActivityWindow.Choice.menuLimit).map {
            ActivityWindow.Choice(id: $0, name: "Example \($0)")
        }
        let matching = ActivityWindow.Choice.matching(choices, query: "  exAMPLE 4  ")
        precondition(matching.first?.id == 4 && matching.allSatisfy { $0.name.contains(" 4") })
        precondition(ActivityWindow.Choice.matching(choices, query: "  ") == choices)
        precondition(ActivityWindow.Choice.matching(choices, query: "missing").isEmpty)
        let day = (0..<8640).map { index -> ActivityFrame in
            var point = batch.point
            point.time = Int64(index * 10 + (index >= 5400 ? 30 : 0))
            return ActivityFrame(point: point, transfer: nil)
        }
        let dense = ArchiveTimeline(day, metric: .traffic, individual: false, source: -1,
                                    now: 86_430, seconds: 86_430)
        var line = Array<Double?>(repeating: 2, count: day.count)
        line[21] = 100
        line[22] = 0
        for i in 3000...3010 { line[i] = nil }
        let vertices = dense.vertices(for: line, columns: 120)
        precondition(vertices.count <= 4 * 120 && vertices.first?.index == 0 && vertices.last?.index == 8639)
        precondition(vertices.contains { $0.index == 21 } && vertices.contains { $0.index == 22 })
        precondition(dense.series[0].count == 8640 && dense.nearest(218) == 22)
        for (a, b) in zip(vertices, vertices.dropFirst()) {
            precondition(a.index < b.index && line[a.index] != nil && line[b.index] != nil)
            let crossesGap = (a.index < 3000 && b.index > 3010) || (a.index < 5400 && b.index >= 5400)
            precondition(b.connected != crossesGap)
        }
        precondition(dense.vertices(for: line, columns: 0).isEmpty)
        batch.point.time = 1030
        try database.append(batch)
        try database.append(batch)
        let adjusted = try database.read(since: 1020, now: 1030, transfer: hash)
        precondition(adjusted.map { $0.point.time } == [1020, 1030])
        let expired = try database.read(since: 0, now: 1030 + LocalActivityStore.seconds, transfer: hash)
        precondition(expired.isEmpty)
        try database.clear()
        precondition(!fm.fileExists(atPath: database.file.path))
        try Data("damaged archive".utf8).write(to: database.file)
        do {
            _ = try database.read(since: 0, now: 1030, transfer: hash)
            preconditionFailure("A damaged activity archive must report a read failure")
        } catch { }
        try database.clear()
        let external = folder.appendingPathComponent("unrelated")
        try Data("keep".utf8).write(to: external)
        try fm.createSymbolicLink(at: database.file, withDestinationURL: external)
        do {
            try database.append(batch)
            preconditionFailure("An alias must not redirect an Activity write")
        } catch { }
        do {
            try database.clear()
            preconditionFailure("An alias must not redirect an Activity clear")
        } catch { }
        let untouched = try Data(contentsOf: external)
        precondition(untouched == Data("keep".utf8))
        try fm.removeItem(at: database.file)
        try testActivityTransitions(state: state, defaults: defaults, folder: folder)
        print("PASS: optional local Activity history, privacy, process metrics, all charts, retention and clearing")
    }

    @MainActor private static func testActivityLayout(_ original: ActivityReading) {
        // Measure the document itself. A ScrollView accepts the proposed
        // window even when a clipped table column or final row is hidden.
        let channel = ActivityChannel(peers: 2_500_000, active: 1_234_567,
                                      down: 502_100_000, up: 175_700_000)
        var point = original
        point.report?.sources = ActivityReport.sources.map { _ in channel }
        point.report?.transports = ActivityReport.transports.map { _ in channel }
        let frames = [ActivityFrame(point: point, transfer: point.rates)]
        for metric in ActivityMeasure.allCases {
            let timeline = ArchiveTimeline(frames, metric: metric, individual: metric.selectable,
                                           source: -1, now: point.time, seconds: 86_400)
            let view = ActivityHistoryContent(timeline: timeline, individual: metric.selectable)
            let host = NSHostingController(rootView: view)
            for viewport in [CGSize(width: 650, height: 380), CGSize(width: 810, height: 480),
                             CGSize(width: 1120, height: 692)] {
                let fit = host.sizeThatFits(in: viewport)
                precondition(fit.width <= viewport.width && fit.height >= viewport.height - 1,
                             "\(metric) did not fill the viewport, got \(fit) in \(viewport)")
                if metric == .sources && viewport.width == 650 {
                    // The nine discovery rows can scroll vertically here.
                    let narrow = host.sizeThatFits(in: CGSize(width: 633, height: 380))
                    precondition(narrow.width <= 633 && narrow.height <= 500)
                } else {
                    precondition(fit.height <= viewport.height + 1,
                                 "\(metric) overflowed, got \(fit) in \(viewport)")
                }
            }
        }
        print("PASS: all Activity charts and comparison columns fit minimum, default and expanded widths")
    }
}

@MainActor private final class ActivitySourceFixture: ActivitySource {
    var state: GUIState
    var commands: [String] = []
    var forced: String?
    private var generation = 0
    private var serial = 0
    private let report: String

    init(state: GUIState) {
        self.state = state
        report = String(state.activitySample.dropFirst())
        self.state.activitySample = ""
    }

    func activityRequest(_ value: String) {
        commands.append(value)
        switch value {
        case "start":
            generation += 1
            serial = 1
        case "sample":
            if let forced {
                state.activitySample = forced
                self.forced = nil
                return
            }
            serial += 1
        case "stop":
            state.activitySample = ""
            return
        default: preconditionFailure("Unexpected activity command")
        }
        state.activitySample = "{\"session\":\(generation),\"serial\":\(serial)," + report
    }
}

extension TorrentLibraryTests {
    @MainActor private static func testActivityTransitions(state: GUIState, defaults: UserDefaults, folder: URL) throws {
        let directory = folder.appendingPathComponent("Transitions", isDirectory: true)
        let database = LocalActivityStore(directory: directory)
        let queue = DispatchQueue(label: "SwellActivityTests")
        let source = ActivitySourceFixture(state: state)
        let model = ActivityWindow(database: database, defaults: defaults, queue: queue)
        let now = Int64(Date().timeIntervalSince1970)
        func readings() throws -> [ActivityFrame] {
            try database.read(since: now - 900, now: now, transfer: nil)
        }
        // Drain the worker, then UI callbacks, including a write that starts
        // a follow-up read. This deliberately does not fire the real timer.
        func drain() {
            for _ in 0..<2 {
                queue.sync {}
                var returned = false
                DispatchQueue.main.async { returned = true }
                let deadline = Date().addingTimeInterval(2)
                while !returned && Date() < deadline {
                    _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
                }
                precondition(returned)
            }
        }

        model.attach(source)
        model.attach(source)
        precondition(source.commands.isEmpty)
        for _ in 0..<8 {
            model.setRecording(true)
            model.setRecording(true)
            model.setRecording(false)
            model.setRecording(false)
        }
        precondition(source.commands == Array(repeating: ["start", "stop"], count: 8).flatMap { $0 })
        model.setRecording(true)
        model.record(now: now - 100)
        drain()
        let oldSession = source.state.activitySample
        model.setRecording(false)
        model.setRecording(true)
        source.forced = oldSession
        model.record(now: now - 90)
        precondition(model.recording && model.problem != nil)
        model.setRecording(false)
        precondition(model.problem == nil)
        model.setRecording(true)
        model.record(now: now - 80)
        drain()
        precondition(model.problem == nil)
        source.forced = source.state.activitySample
        model.record(now: now - 75)
        model.record(now: now - 70)
        drain()
        let fresh = try readings().map { $0.point.time }
        precondition(fresh == [now - 100, now - 80, now - 70])

        model.setViewing(true)
        queue.sync {} // Let the old read finish with its UI reply still queued.
        model.transferID = 5
        model.seconds = 900
        drain()
        precondition(model.frames.count == 3 && model.frames.first?.transfer?.ratio == 0.25)
        queue.suspend()
        model.transferID = 1
        model.seconds = 3600
        model.transferID = 5
        model.setViewing(false)
        queue.resume()
        drain()
        precondition(model.frames.isEmpty && model.choices.isEmpty && model.recording)
        model.setViewing(true)
        model.transferID = 5
        drain()
        // The same GUI row ID can refer to a different transfer after restore.
        source.state.torrents[0].infoHash = String(repeating: "2", count: 40)
        source.state.torrents[0].ratio = 0.75
        model.record(now: now - 60)
        drain()
        precondition(model.frames.map { $0.transfer?.ratio } == [nil, nil, nil, 0.75])
        source.state.torrents[0].ratio = 0.8
        model.record(now: now - 60)
        drain()
        precondition(model.frames.map { $0.transfer?.ratio } == [nil, nil, nil, 0.8])

        queue.suspend()
        let count = source.commands.count
        model.record(now: now - 50)
        model.record(now: now - 45)
        precondition(source.commands.count == count + 1) // at most one waiting write
        model.setRecording(false)
        model.setRecording(true)
        model.record(now: now - 40)
        queue.resume()
        drain()
        let afterDelay = try readings().map { $0.point.time }
        precondition(!afterDelay.contains(now - 50) && afterDelay.last == now - 40)

        queue.suspend()
        model.record(now: now - 30)
        model.clear()
        model.clear()
        model.setRecording(false)
        model.setRecording(true)
        model.setRecording(false)
        model.record(now: now - 25)
        precondition(model.frames.isEmpty && defaults.bool(forKey: ActivityWindow.pendingClear))
        queue.resume()
        drain()
        let empty = try readings()
        precondition(empty.isEmpty && !model.recording && !defaults.bool(forKey: ActivityWindow.pendingClear))
        precondition(!FileManager.default.fileExists(atPath: database.file.path))

        model.setRecording(true)
        for _ in 0..<3 {
            source.forced = "{"
            model.record(now: now - 20)
        }
        precondition(!model.recording && model.problem != nil)
        model.setRecording(true)
        let other = ActivitySourceFixture(state: state)
        NotificationCenter.default.post(name: .swellStoreClosing, object: other)
        model.record(now: now - 10)
        NotificationCenter.default.post(name: .swellStoreClosing, object: source)
        let closed = source.commands
        model.record(now: now)
        model.setRecording(false)
        model.setViewing(true)
        model.clear()
        model.terminate()
        drain()
        let final = try readings()
        precondition(defaults.bool(forKey: ActivityWindow.preference))
        precondition(source.commands == closed && final.map { $0.point.time } == [now - 10])
        precondition(model.frames.isEmpty && model.choices.isEmpty)

        // A quit while deletion is delayed may outlive the bounded drain.
        // On restart, hide old frames and finish clearing before capture.
        let delayedQueue = DispatchQueue(label: "SwellActivityTests.delayed")
        delayedQueue.suspend()
        var interrupted: ActivityWindow? = ActivityWindow(database: database, defaults: defaults, queue: delayedQueue)
        let didRelease = { [weak interrupted] in interrupted == nil }
        interrupted?.attach(other)
        interrupted?.clear()
        let start = ProcessInfo.processInfo.systemUptime
        interrupted?.terminate()
        interrupted = nil
        precondition(didRelease() && ProcessInfo.processInfo.systemUptime - start < 1)
        precondition(defaults.bool(forKey: ActivityWindow.pendingClear))
        precondition(FileManager.default.fileExists(atPath: database.file.path))
        let reopened = ActivityWindow(database: database, defaults: defaults, queue: queue)
        let restored = ActivitySourceFixture(state: state)
        queue.suspend()
        reopened.attach(restored)
        reopened.setViewing(true)
        precondition(restored.commands.isEmpty && reopened.frames.isEmpty)
        queue.resume()
        drain()
        precondition(restored.commands == ["start"] && !defaults.bool(forKey: ActivityWindow.pendingClear))
        precondition(!FileManager.default.fileExists(atPath: database.file.path))
        reopened.record(now: now)
        drain()
        delayedQueue.resume()
        delayedQueue.sync {}
        drain()
        let afterLateClear = try readings()
        precondition(afterLateClear.map { $0.point.time } == [now])
        reopened.setRecording(false)
        reopened.terminate()
        // A hidden recorder persists a sample without publishing chart
        // changes. Unrelated row mutations and focus must not start a read.
        let small = LocalActivityStore(directory: folder.appendingPathComponent("FastPath"),
                                       sampleLimit: 6, transferLimit: 2)
        let fast = ActivityWindow(database: small, defaults: defaults, queue: queue)
        let fixture = ActivitySourceFixture(state: state)
        fast.attach(fixture)
        fast.setRecording(true)
        var publications = 0
        let observation = fast.objectWillChange.sink { _ in publications += 1 }
        defer { observation.cancel() }
        fast.record(now: now - 120)
        drain()
        precondition(publications == 0 && fast.frames.isEmpty && fast.choices.isEmpty)
        fast.setViewing(true)
        drain()
        fast.transferID = 5
        drain()
        precondition(fast.frames.first?.transfer?.ratio == 0.25)
        let key = Notification(name: NSWindow.didBecomeKeyNotification)
        publications = 0
        let before = fixture.commands
        for _ in 0..<512 { fixture.state.torrents[1].downloaded += 1 }
        for _ in 0..<3 { fast.windowDidBecomeKey(key) }
        drain()
        precondition(publications == 0 && fixture.commands == before)
        fast.record(now: now - 110)
        drain()
        precondition(publications == 1 && fast.frames.count == 2 && !fast.loading)
        fast.setObscured(true)
        fast.record(now: now - 100)
        drain()
        fast.record(now: now - 90)
        drain()
        precondition(publications == 1 && fast.frames.count == 2)
        fast.setObscured(false)
        drain()
        precondition(fast.frames.map { $0.transfer?.ratio } == [nil, nil, 0.25, 0.25])
        fixture.state.torrents[0].ratio = 0.5
        fast.record(now: now - 80)
        drain()
        precondition(fast.frames.map { $0.transfer?.ratio } == [nil, nil, nil, 0.25, 0.5])

        // Switching selection during a write must not miss its new frame
        // or apply the previous transfer's ratio to the new selection.
        queue.suspend()
        fast.record(now: now - 70)
        fast.transferID = 1
        queue.resume()
        drain()
        precondition(fast.frames.count == 6 && fast.frames.allSatisfy { $0.transfer == nil })
        fast.transferID = 5
        drain()
        precondition(fast.frames.last?.transfer?.ratio == 0.5)
        fast.setObscured(true)
        fixture.state.torrents[0].ratio = 0.6
        fast.record(now: now - 80)
        drain()
        fast.setObscured(false)
        drain()
        precondition(fast.frames.last?.point.time == now - 80 && fast.frames.last?.transfer?.ratio == 0.6)
        queue.suspend()
        fast.record(now: now - 60)
        fixture.state.torrents.removeFirst()
        queue.resume()
        drain()
        precondition(fast.transferID == -1 && fast.frames.last?.point.time == now - 60)
        precondition(fast.frames.allSatisfy { $0.transfer == nil })
        fast.setRecording(false)
        fast.terminate()
        print("PASS: Activity hidden and visible updates, focus, selection, retention and bounded graph paths")
        print("PASS: delayed Activity updates, rapid opt-in, stale responses, clear on quit and relaunch")
    }
}

extension TorrentLibraryTests {
    /// Called only after attaching the isolated test dylib. No poll action,
    /// network worker, timer or history file is needed to exercise the wire.
    @MainActor static func testActivityBridge() {
        let store = GUIStore()
        store.activityRequest("start")
        let first = store.state.activitySample
        guard let report = ActivityReport.decode(first) else {
            preconditionFailure("Missing Activity response from the test bridge")
        }
        precondition(report.sources.count == 9 && report.transports.count == 3)
        precondition(report.lagMs < 0 && report.hits == 0 && report.attempts == 0)
        let fields = guiBridgeEncodeRequestFields(actionTag: guiActionTag(.library([], "activity", "sample")),
                                                  state: store.state)
        precondition(!fields.contains { $0.fieldId == 112 })
        store.activityRequest("sample")
        let next = store.state.activitySample
        precondition(first != next && ActivityReport.decode(next) != nil)
        store.activityRequest("stop")
        precondition(store.state.activitySample.isEmpty)
        store.activityRequest("sample")
        precondition(store.state.activitySample.isEmpty)
        print("PASS: generated GUIStore and Nim Activity response, isolated and output only")
    }
}
