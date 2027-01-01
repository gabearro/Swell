import AppKit
import SwiftUI

extension TorrentLibraryTests {
    @MainActor static func testDetailRefresh() {
        let launch = GUIStore.libraryScene()
        precondition(launch.libraryWindow.covered && !launch.state.pollActive)
        launch.libraryWindow.setCovered(false, in: launch)
        precondition(!launch.libraryWindow.covered && !launch.state.pollActive)
        let store = GUIStore()
        var rows = [Torrent(id: 1, state: "seeding"), Torrent(id: 2, state: "downloading")]
        var files = [TorrentFile(path: "Example.iso")]
        var peers = [PeerInfo(transport: "uTP")]
        var trackers = [TrackerInfo(status: "pending")]
        func pane(_ tab: TransferTab, id: Int = 1, dark: Bool = false, report: String = "") -> TransferPanes {
            TransferPanes(store: store, tab: tab.rawValue, isDark: dark, selectedID: id,
                          torrents: rows, files: files, peers: peers, trackers: trackers, exchange: report)
        }
        func overview(_ history: String = "", report: String = "") -> Component_SelectedOverview {
            Component_SelectedOverview(store: store, isDark: false, selected: rows[0], history: history, report: report)
        }
        let initial = overview(), table = pane(.peers)
        var hidden = table
        hidden.obscured = true
        var later = pane(.pieces, id: 2)
        later.obscured = true
        precondition(hidden == later && hidden != table)
        let host = TransferPanes.Container(frame: .zero)
        host.present(hidden)
        host.present(later)
        precondition(host.subviews.isEmpty)
        host.present(table)
        precondition(host.subviews.count == 1)
        host.present(later)
        precondition(host.subviews.count == 1)
        let pending = PieceMapView(data: "3", pieceCount: 1, isDark: false, transferID: 1,
                                   layout: "pending", store: store)
        store.state.selectedTorrentId = 1
        store.state.pieceLayout = "pending"
        store.state.detailTab = TransferTab.peers.rawValue
        precondition(pending.pendingLayoutOwner == nil)
        store.state.detailTab = TransferTab.pieces.rawValue
        precondition(pending.pendingLayoutOwner == 1)
        store.libraryWindow.setCovered(true, in: store)
        precondition(pending.pendingLayoutOwner == nil)
        store.libraryWindow.setCovered(false, in: store)
        precondition(pending.pendingLayoutOwner == 1)
        store.state.selectedTorrentId = 2
        precondition(pending.pendingLayoutOwner == nil)
        store.state.selectedTorrentId = 1
        store.state.pieceLayout = "[]"
        precondition(pending.pendingLayoutOwner == nil)
        print("PASS: hidden detail hosts stay lazy and pending piece layout resumes only for its visible owner")
        rows[1].downloadRate += 1024
        precondition(initial == overview() && table == pane(.peers))
        precondition(initial != overview("new graph sample"))
        precondition(initial != overview(report: "new upload demand"))
        precondition(table != pane(.peers, id: 2) && table != pane(.peers, dark: true))
        precondition(table != pane(.files))
        let filePane = pane(.files), trackerPane = pane(.trackers)
        files[0].progress = 0.25
        precondition(filePane != pane(.files) && table == pane(.peers))
        precondition(trackerPane != pane(.trackers, report: "new report"))
        trackers[0].status = "working"
        precondition(trackerPane != pane(.trackers) && table == pane(.peers))
        peers[0].uploadRate = 1024
        precondition(table != pane(.peers))
        let active = pane(.peers)
        rows[0].introductions.active = 1
        precondition(initial != overview() && active != pane(.peers))
        print("PASS: details react to their transfer and visible data independently")
    }

    @MainActor private static func testOverviewLocation() {
        let store = GUIStore()
        let row = Torrent(id: 1, infoHash: "abc", state: "downloading",
                          addedDate: "2026-12-01", downloadDir: "/Downloads")
        let initial = OverviewLocation(store: store, torrent: row)
        var active = row
        active.progress = 0.6
        active.downloadRate = 65536
        active.downloaded = 1048576
        precondition(initial == OverviewLocation(store: store, torrent: active))
        precondition(initial != OverviewLocation(store: GUIStore(), torrent: row))
        // Changes to the target, available commands or labels must get
        // through even when the folder path itself stays the same.
        let changes: [(inout Torrent) -> Void] = [
            { $0.id += 1 }, { $0.infoHash = "def" }, { $0.addedDate = "2026-12-02" },
            { $0.downloadDir = "/Moved" }, { $0.seedSource = "file" },
            { $0.pendingAction = "removing" }, { $0.state = "moving" }
        ]
        for change in changes {
            var updated = row
            change(&updated)
            precondition(initial != OverviewLocation(store: store, torrent: updated))
        }
        print("PASS: Overview folder controls track identity, location and action changes")
    }

    @MainActor static func testTransferActivity() {
        testDetailRefresh()
        testOverviewLocation()
        let wire = #"""
        {"id":5,"diagnosis":"Waiting for disk",
         "resumeReason":"Coarse file timestamps require verification.",
         "samples":[
           {"time":1,"down":5000,"up":1,"disk":300},
           {"time":61,"down":1000,"up":5},
           {"time":121,"clockTime":1800000121,"down":200,"up":30,"verified":150,"disk":160,"read":100,"hash":180,
            "queueBytes":1024,"queueDepth":2,"queueLimit":4096,"diskWaitMs":1.25,
            "peers":8,"interested":5,"choked":2,"pending":3,"requests":15,"requestTarget":45,
            "received":8000,"verifiedBytes":6200,"duplicateBytes":40,"samplesSent":10,"sampledBytes":128,
            "resumeHits":25,"resumeMisses":12,"sampleSpacing":64},
           {"time":91,"down":250,"up":40,"received":0,"duplicateBytes":0},
           {"time":117,"down":240,"up":50,"received":10,"duplicateBytes":20}],
         "events":[
           {"time":9,"kind":"lsd","message":"Found a peer"},
           {"time":10,"kind":"network","message":"Connected"},
           {"time":12,"kind":"nat","message":"No gateway","level":"warning"},
           {"time":11,"kind":"tracker","message":"Failed","level":"error"},
           {"time":13,"kind":"holepunch","message":"Connected"}]}
        """#
        precondition(TransferTrace.decode("", for: 5) == nil)
        precondition(TransferTrace.decode("{", for: 5) == nil)
        precondition(TransferTrace.decode(wire, for: 6) == nil)
        let trace = TransferTrace.decode(wire, for: 5)!
        precondition(trace.diagnosis == "Waiting for disk")
        precondition(trace.resumeReason == "Coarse file timestamps require verification.")
        precondition(trace.history(kind: "all").map(\.time) == [13, 12, 11, 10, 9])
        precondition(trace.history(kind: "network").map(\.time) == [10])
        precondition(trace.history(kind: "lsd").map(\.time) == [9])
        precondition(trace.history(kind: "nat").first?.level == "warning")
        precondition(trace.history(kind: "tracker").first?.level == "error")
        precondition(trace.history(kind: "holepunch").count == 1)
        precondition(trace.history(kind: "other").isEmpty)
        precondition(trace.recent(seconds: 30).map(\.time) == [91, 117, 121])
        precondition(trace.recent(seconds: 60).map(\.time) == [61, 91, 117, 121])
        precondition(trace.recent(seconds: 120).map(\.time) == [1, 61, 91, 117, 121])
        precondition(trace.samples.last?.duplicateShare == 0.005)
        precondition(trace.samples[2].duplicateShare == nil && trace.samples[3].duplicateShare == nil)
        precondition(trace.samples.last?.sampleSpacing == 64 && trace.samples.last?.verifiedBytes == 6200)
        precondition(trace.samples.last?.queueDepth == 2 && trace.samples.last?.queueLimit == 4096)
        precondition(trace.samples.last?.interested == 5 && trace.samples.last?.choked == 2)
        let plot = ActivityPlot(trace, metric: .traffic, seconds: 30, dark: false)
        precondition(plot.times == [91, 117, 121] && plot.maximum == 250)
        precondition(plot.clockTimes == [91, 117, 1800000121])
        precondition(plot.position(0) == 0 && plot.position(2) == 1)
        precondition(plot.position(1) > 0.85 && plot.nearest(to: 0.89) == 1)
        precondition(plot.lines[2].values == [nil, nil, 150])
        let maxima: [ActivityMetric: Double] = [.traffic: 5000, .storage: 300, .requests: 45,
                                                .queue: 1024, .peers: 8, .latency: 1.25, .pending: 3]
        for metric in ActivityMetric.allCases {
            let series = ActivityPlot(trace, metric: metric, seconds: 120, dark: true)
            precondition(series.maximum == maxima[metric])
            precondition(metric.format(nil) == "—" && metric.format(-1) == "—")
        }
        let empty = TransferTrace.decode(#"{"id":5,"samples":[],"events":[]}"#, for: 5)!
        let blank = ActivityPlot(empty, metric: .traffic, seconds: 120, dark: false)
        precondition(blank.lines.isEmpty && blank.nearest(to: 1) == nil)

        var torrent = Torrent(id: 5, optimisticAccepted: 8, optimisticConfirmed: 3,
                              optimisticRejected: 1, optimisticPending: 2)
        precondition(CheckOutcomes(torrent).confirmationShare == 0.75)
        precondition(CheckOutcomes(Torrent()).confirmationShare == nil)
        let dashboard = TransferActivity(torrent: torrent, encoded: wire, isDark: false)
        torrent.name = "Name changed"
        precondition(TransferActivity(torrent: torrent, encoded: wire, isDark: false) == dashboard)
        torrent.optimisticPending = 1
        precondition(TransferActivity(torrent: torrent, encoded: wire, isDark: false) != dashboard)
        let fit = NSHostingController(rootView: dashboard).sizeThatFits(in: CGSize(width: 320, height: 900))
        precondition(fit.width <= 320 && fit.height > 100, "Activity card at narrow width: \(fit)")
        print("PASS: sampled graph windows, diagnostics, event filters and selection changes")
        testActivityGraph()
        testPieceExplorer()
        testSwarmAvailability()
        testAvailabilityFrames()
        testScheduleDraft()
    }

    @MainActor private static func testActivityGraph() {
        // A paused transfer must not draw a steady rate across missing time.
        let json = #"""
        {"id":5,"events":[],"samples":[
            {"time":100,"down":100,"up":0},
            {"time":110,"down":66,"up":0},
            {"time":111,"down":66,"up":0},
            {"time":113,"down":66,"up":0},
            {"time":120,"down":66,"up":0}]}
        """#
        let trace = TransferTrace.decode(json, for: 5)!
        let plot = ActivityPlot(trace, metric: .traffic, seconds: 20, dark: false)
        for scale: CGFloat in [1, 2] {
            let graph = ActivityGraph(plot: plot).frame(width: 200, height: 100)
            let renderer = ImageRenderer(content: graph.environment(\.displayScale, scale))
            renderer.scale = scale
            let bitmap = NSBitmapImageRep(cgImage: renderer.cgImage!)
            func hasLine(at x: Int) -> Bool {
                (3..<(bitmap.pixelsHigh - 3)).contains { y in
                    bitmap.colorAt(x: Int(scale) * x, y: y)!.alphaComponent > 0.6
                }
            }
            precondition(!hasLine(at: 50) && hasLine(at: 114) && !hasLine(at: 160))
        }
        print("PASS: sampled chart renders pauses as gaps at 1× and 2×")
    }

    @MainActor private static func testScheduleDraft() {
        precondition(TransferScheduleRule.decode("") == [] && TransferScheduleRule.decode("[]") == [])
        precondition(TransferScheduleRule.decode("malformed") == nil)
        let wire = #"[{"name":"Evening","days":65,"start":1380,"end":120,"download":1024,"upload":0}]"#
        let rules = TransferScheduleRule.decode(wire)!
        var draft = ScheduleDraft(rules[0])
        precondition(draft.usesDay(0) && draft.usesDay(6) && !draft.usesDay(1))
        precondition(draft.timing.contains("Overnight"))
        for minutes in [0, 1, 59, 120, 1399, 1439] {
            precondition(ScheduleDraft.minutes(ScheduleDraft.clock(minutes)) == minutes)
        }
        draft.start = draft.end
        precondition(draft.timing.contains("24 hours"))
        draft.setDay(6, on: false)
        draft.setDay(0, on: false)
        precondition(draft.days == 0 && draft.issue != nil && ScheduleDraft.encode([draft]) == nil)
        draft.setDay(4, on: true)
        precondition(draft.days == 16 && draft.issue == nil)
        for invalid in ["", "-1", "1.5", "10000001"] {
            draft.upload = invalid
            precondition(ScheduleDraft.encode([draft]) == nil)
        }
        draft.upload = "10000000"
        draft.name = "  Friday  "
        let allDay = TransferScheduleRule(name: "Friday", days: 16, start: 120, end: 120,
                                          download: 1024, upload: 10_000_000)
        let staged = ScheduleDraft.encode([draft, ScheduleDraft(rules[0])])!
        precondition(TransferScheduleRule.decode(staged) == [allDay, rules[0]])
        precondition(ScheduleDraft.encode(Array(repeating: draft, count: 129)) == nil)
        draft.name = String(repeating: "☀️", count: 65)
        precondition(draft.issue != nil)
        draft.name = String(repeating: "🌙", count: 128)
        precondition(draft.issue == nil && ScheduleDraft.encode(Array(repeating: draft, count: 128)) == nil)
        var state = GUIState()
        state.scheduleRules = wire
        state.activeSchedule = "Evening"
        state.maxConcurrent = "4"
        let store = GUIStore(initial: state)
        // The three rows participate directly in the native grouped Form.
        // Measure the intrinsic control heights without container spacing.
        let row = NSHostingController(rootView: VStack(spacing: 0) {
            TransferScheduleSettings(store: store).controlSize(.small)
        })
        let size = row.sizeThatFits(in: CGSize(width: 440, height: 100))
        precondition(size.width <= 440 && size.height <= 70)
        precondition(store.state.scheduleRules == wire && store.state.activeSchedule == "Evening" &&
                     store.state.maxConcurrent == "4")
        print("PASS: schedule order, local minutes, day masks and invalid drafts")
    }

    @MainActor private static func testPieceExplorer() {
        let sparse = "6:0:2:2::1.5:host1|%3A%3A1,3:4:1:3:peer1|peer2::host1,0:1:0:1,7:1:0:1"
        let activity = PieceActivity(sparse, pieceCount: 7)
        precondition(activity.active == [0, 3])
        precondition(activity.next(after: nil) == 0 && activity.next(after: 0) == 3)
        precondition(activity.next(after: 3) == 0 && activity.next(after: 6) == 0)
        precondition(activity.records[3]?.requesters == ["peer1", "peer2"])
        precondition(activity.records[3]?.contributors == ["host1"])
        precondition(activity.records[3]?.blocks == "1 of 3 blocks")
        precondition(activity.records[3]?.verificationMs == nil)
        precondition(activity.records[6]?.verificationMs == 1.5)
        precondition(activity.records[6]?.contributors == ["host1", "::1"])
        let malformed = PieceActivity("oops,-1:2:2:4,1::0:1,2:0:4:1:stale:nan", pieceCount: 3)
        precondition(malformed.next(after: nil) == nil && malformed.records.count == 1)
        precondition(malformed.records[2]?.requesters.isEmpty == true)
        precondition(malformed.records[2]?.blocks == nil && malformed.records[2]?.verificationMs == nil)

        let files = [TorrentFile(index: 0, path: "A", size: 23, padLength: 9),
                     TorrentFile(index: 1, path: "Empty", size: 0),
                     TorrentFile(index: 2, path: "B", size: 12, padLength: 4),
                     TorrentFile(index: 3, path: "C", size: 51)]
        let index = PieceFileIndex(files)
        var map = PieceMapView(data: "1121356", pieceCount: 7, isDark: false,
                               recentChecks: "6", availability: "ABCEH+/", requests: sparse,
                               pieceLength: 16, totalSize: 86, files: files, transferID: 8,
                               torrentFormat: "v2")
        precondition(map.byteRange(-1, in: index) == nil && map.byteRange(7, in: index) == nil)
        precondition(map.byteRange(6, in: index) == 96..<99)
        precondition(map.byteRange(1, in: index) == 16..<23)
        precondition(map.byteRange(2, in: index) == 32..<44)
        precondition(map.byteRange(2, in: PieceFileIndex([])) == nil)
        precondition(index.matches(map.byteRange(1, in: index)!).map(\.path) == ["A"])
        precondition(index.matches(23..<32).isEmpty)
        precondition(index.matches(32..<44).map(\.path) == ["B"])
        var legacy = map
        legacy.torrentFormat = "Hybrid"
        precondition(legacy.byteRange(6, in: index) == 96..<99)
        legacy = PieceMapView(data: "112135", pieceCount: 6, isDark: false,
                              pieceLength: 16, totalSize: 86, files: files, torrentFormat: "v1")
        legacy.files[0].padLength = 0
        legacy.files[2].padLength = 0
        let packed = PieceFileIndex(legacy.files)
        precondition(legacy.byteRange(5, in: packed) == 80..<86)
        precondition(packed.matches(legacy.byteRange(2, in: packed)!).map(\.path) == ["B", "C"])
        let padded = PieceFileIndex([TorrentFile(index: 0, path: "A", size: 2),
                                     TorrentFile(index: 1, path: "B", size: 11, padLength: 3),
                                     TorrentFile(index: 2, path: "C", size: 73)])
        precondition(legacy.byteRange(0, in: padded) == 0..<13)
        precondition(padded.matches(legacy.byteRange(0, in: padded)!).map(\.path) == ["A", "B"])
        precondition(legacy.byteRange(5, in: padded) == 80..<89)
        precondition(map.copies(0) == 0 && map.copies(5) == 62 && map.copies(6) == 63)
        precondition(map.status(5) == "Check pending" && map.status(6).contains("Verified"))
        precondition(map.selectionDescription(nil, activity: activity) == "No piece selected")
        precondition(map.selectionDescription(7, activity: activity) == "No piece selected")
        precondition(map.selectionDescription(3, activity: activity) ==
                     "Piece 4 of 7, Partial, 4 peers, 1 of 3 blocks, 4 requests")
        precondition(map.selectionDescription(6, activity: activity).contains("63 or more peers"))
        let state = map.tile(0, columns: 4)
        precondition(state.activeOffsets == [0, 3] && state.recentOffsets == [6])
        let swarm = SwarmAvailability(map.availabilitySource!)!
        let heat = map.tile(0, columns: 4, recent: [6], activity: activity, layer: .availability, swarm: swarm)
        precondition(heat.cells.elementsEqual("0122344".utf8))
        precondition(swarm.bands.map(\.label) == ["0", "1", "2–4", "7", "62+"])
        precondition(heat.activeOffsets.isEmpty && heat.recentOffsets.isEmpty)
        let load = map.tile(0, columns: 4, recent: [6], activity: activity, layer: .requests,
                            pitch: 16, selected: 3)
        precondition(load.cells.elementsEqual("1003000".utf8))
        precondition(load.pitch == 16 && load.selectedOffset == 3)
        precondition(map.automaticPitch(in: CGSize(width: 480, height: 240)) == 24)
        precondition(map.automaticPitch(in: CGSize(width: 140, height: 20)) == 20)
        precondition(map.automaticPitch(in: .zero) == 8)
        let large = PieceMapView(data: "", pieceCount: 1_000_000, isDark: true)
        precondition(large.automaticPitch(in: CGSize(width: 1200, height: 850)) == 8)
        let viewport = CGSize(width: 480, height: 240)
        for zoom: CGFloat in [0, 6, 8, 12, 16, 24] {
            let grid = large.visibleGrid(in: viewport, pitch: zoom)!
            precondition(grid.pitch == (zoom == 0 ? large.automaticPitch(in: viewport) : zoom))
            precondition(grid.piece(in: 0, at: CGPoint(x: grid.pitch, y: 0)) == 1)
        }
        let first = PieceMapView.Grid(count: 3, columns: 20, pitch: 24, height: 240)
        precondition(first.piece(in: 0, at: CGPoint(x: 70, y: 22)) == 2)
        let grid = PieceMapView.Grid(count: 7, columns: 3, pitch: 16, height: 48)
        precondition(grid.tileCount == 2 && grid.capacity == 6)
        precondition(grid.piece(in: 0, at: CGPoint(x: 47, y: 30)) == 5)
        precondition(grid.piece(in: 0, at: CGPoint(x: 48, y: 0)) == nil)
        precondition(grid.piece(in: 1, at: .zero) == 6)
        precondition(grid.piece(in: 1, at: CGPoint(x: 16, y: 0)) == nil)
        let layout = NSHostingController(rootView: map)
        let minimum = layout.sizeThatFits(in: CGSize(width: 360, height: 0))
        precondition(minimum.width <= 360 && minimum.height <= 280, "Narrow map: \(minimum)")
        var same = map
        same.files[0].progress = 0.5
        precondition(map == same)
        same.transferID += 1
        precondition(map != same)
        map.availability = ""
        precondition(map.copies(0) == nil)
        map.totalSize = .infinity
        precondition(map.byteRange(0, in: index) == nil)
        print("PASS: request snapshots, heatmap tiles, zoom hit testing and padded file ranges")
    }

    @MainActor private static func testAvailabilityFrames() {
        let cache = SwarmAvailability.Cache()
        let quick = SwarmAvailability.Source("IJKL", count: 4, owner: 1)!
        precondition(!quick.needsWorker)
        // The first render of an ordinary torrent must have complete colors
        // even before SwiftUI runs onChange or a background task.
        precondition(cache.frame(for: quick)?.scale?.bands[1].lower == 8)
        precondition(cache.frame(for: nil) == nil)
        func large(_ value: String, _ owner: Int = 1) -> SwarmAvailability.Source {
            SwarmAvailability.Source(String(repeating: value, count: 65_536), count: 65_536, owner: owner)!
        }
        func waitFor(_ source: SwarmAvailability.Source) {
            let deadline = Date().addingTimeInterval(10)
            while cache.frame(for: source)?.source != source && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            precondition(cache.frame(for: source)?.scale?.source == source)
        }
        let first = large("B"), second = large("I"), newest = large("Z")
        precondition(first.needsWorker)
        cache.update(first, visible: false)
        waitFor(first)
        cache.update(second, visible: true)
        // Updates arrive before the first completion can run on the main actor.
        for i in 0..<20 { cache.update(i.isMultiple(of: 2) ? first : newest, visible: true) }
        precondition(cache.frame(for: newest)?.source == first)
        waitFor(newest)
        precondition(cache.frame(for: newest)?.scale?.bands.last?.upper == 25)
        let next = large("L", 2)
        cache.update(second, visible: true)
        precondition(cache.frame(for: next) == nil)
        cache.update(next, visible: true)
        waitFor(next)
        precondition(cache.frame(for: first) == nil)
        cache.update(nil, visible: true)
        precondition(cache.frame(for: next) == nil)
        print("PASS: immediate, prewarmed and latest availability frames respect transfer ownership")
    }

    @MainActor private static func testSwarmAvailability() {
        func scale(_ text: String, _ count: Int) -> SwarmAvailability {
            SwarmAvailability(.init(text, count: count, owner: 5)!)!
        }
        let none = scale("AAA", 3)
        precondition(none.bands.count == 1 && none.cells(in: 0..<3).elementsEqual("000".utf8))
        precondition(none.summary.contains("No connected peer"))
        precondition(none.tooltip(0) == "Piece 1 · 0 peers")
        for text in ["B", "BBB", "ABBB"] {
            let uniform = scale(text, text.count)
            precondition(uniform.bands.count == 2 && uniform.rarity(1) == nil)
            precondition(uniform.cells(in: text.count - 1..<text.count) == [0x32])
        }
        // All four counts would previously have shown the same 8+ color.
        // A cell's shade depends on the entire swarm, including offscreen tiles.
        let activity = PieceActivity("", pieceCount: 4)
        var map = PieceMapView(data: "3333", pieceCount: 4, isDark: false,
                               availability: "IJKL", transferID: 5)
        let before = SwarmAvailability(map.availabilitySource!)!
        precondition(before.cells(in: 0..<4).elementsEqual("1234".utf8))
        precondition(before.tooltip(0) == "Piece 1 · 8 peers · Rarest available")
        let original = map.tile(0, columns: 2, recent: [], activity: activity, layer: .availability,
                                rows: 1, swarm: before)
        map.availability = "IJBC"
        let after = SwarmAvailability(map.availabilitySource!)!
        let live = map.tile(0, columns: 2, recent: [], activity: activity, layer: .availability,
                            rows: 1, swarm: after)
        precondition(original.cells.elementsEqual("12".utf8) && live.cells.elementsEqual("34".utf8))
        precondition(map.selectionDescription(0, activity: activity, swarm: before).contains("8 peers, Rarest"))
        precondition(!map.selectionDescription(0, activity: activity, swarm: after).contains("Rarest"))
        let sparse = scale(String(repeating: "A", count: 99_990) + "IJKLLLMMM+", 100_000)
        precondition(sparse.bands[0].pieces == 99_990 && sparse.bands[1].lower == 8)
        precondition(sparse.bands.map(\.pieces).reduce(0, +) == 100_000)
        let tail = sparse.cells(in: 99_990..<100_000)
        precondition(tail == tail.sorted() && Set(tail).count == 4 && tail[0] == 0x31)
        precondition(tail[3] == tail[5] && tail[6] == tail[8] && tail[9] == 0x34)

        // One-digit legacy snapshots cap at 63+. New wider snapshots retain
        // exact counts, including the boundary value itself.
        for (text, copies) in [(":A/", 63), (":BA", 64), ("://", 4095), (":BAA", 4096),
                                (":BAAA", 262_144), (":BAAAA", 16_777_216), (":B/////", Int(Int32.max))] {
            let exact = scale(text, 1)
            precondition(exact.source.copies(0) == copies && exact.source.copies(1) == nil)
            precondition(exact.bands[1].label == String(copies) && !exact.source.saturated(copies))
        }
        map.availability = ":AAA/BABA"
        let wide = SwarmAvailability(map.availabilitySource!)!
        precondition(wide.bands.map(\.label) == ["0", "63", "64"])
        precondition(wide.tooltip(1) == "Piece 2 · 63 peers · Rarest available")
        precondition(map.selectionDescription(1, activity: activity, swarm: wide).contains("63 peers, Rarest"))
        precondition(SwarmAvailability.Source(":", count: 0, owner: 5) == nil)
        for text in ["A", ":AA", ":AAAAA", ":??????????????", "??", "://////B/////"] {
            let invalid = SwarmAvailability.Source(text, count: 2, owner: 5)
            precondition(invalid.flatMap(SwarmAvailability.init) == nil)
        }
        for dark in [false, true] {
            let colors = PieceLayer.availability.palette(dark: dark)
            let lightness = colors.dropFirst().map { $0.resolve(in: EnvironmentValues()).green }
            precondition(colors[0] != colors[1] && Set(lightness).count == 4)
            precondition(dark ? lightness == lightness.sorted(by: >) : lightness == lightness.sorted())
            let legend = PieceMapView.AvailabilityLegend(swarm: sparse, dark: dark).font(.caption)
            let size = NSHostingController(rootView: legend).sizeThatFits(in: CGSize(width: 308, height: 100))
            precondition(size.width <= 308 && size.height > 0 && size.height < 60)
        }
        print("PASS: swarm-relative availability, uniform counts, sparse tiles, exact wide values and live changes")
    }
}
