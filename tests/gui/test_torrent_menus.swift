import AppKit
import Observation
import SwiftUI

extension TorrentLibraryTests {
    @MainActor static func testUpdateMenu() {
        let bundle = URL(fileURLWithPath: "/Applications/Swell.app")
        let info: [String: Any] = [
            "CFBundleShortVersionString": "1.0", "CFBundleVersion": "91",
            "CPSBuildCommit": "80fbb716afa0af8c64677eb44b28cc663ec2b1fe",
            "SUFeedURL": "https://example.invalid/appcast.xml", "SUPublicEDKey": "fixture",
            "SUVerifyUpdateBeforeExtraction": true,
            "SURequireSignedFeed": true, "SURequireFeedBundleIdentifier": true
        ]
        let release = SwellBuild(bundleURL: bundle, info: info)
        precondition(release.hasReleaseFeed && release.title == "Swell 1.0")
        precondition(release.detail == "Build 91 · 80fbb716")
        for key in ["CPSBuildCommit", "SUFeedURL", "SUPublicEDKey", "SURequireSignedFeed",
                    "SUVerifyUpdateBeforeExtraction", "SURequireFeedBundleIdentifier"] {
            var local = info
            local.removeValue(forKey: key)
            precondition(!SwellBuild(bundleURL: bundle, info: local).hasReleaseFeed)
        }
        var insecure = info
        insecure["SUFeedURL"] = "http://example.invalid/appcast.xml"
        precondition(!SwellBuild(bundleURL: bundle, info: insecure).hasReleaseFeed)
        precondition(!SwellBuild(bundleURL: bundle.deletingLastPathComponent(), info: info).hasReleaseFeed)
        precondition(SwellBuild.releases.absoluteString == "https://github.com/gabearro/Swell/releases")
        // Even a Sparkle-linked command-line fixture must stay offline.
        precondition(!SwellBuild.current.supportsUpdates)
        #if canImport(Sparkle)
        precondition(release.supportsUpdates)
        SwellUpdates.shared.start()
        precondition(!SwellUpdates.shared.canCheck)
        #else
        precondition(!release.supportsUpdates)
        #endif
        if #available(macOS 14.4, *) {
            let menu = NSHostingMenu(rootView: SwellUpdateButton())
            menu.update()
            menu.delegate?.menuNeedsUpdate?(menu)
            precondition(menu.item(withTitle: "View GitHub Releases…")?.isEnabled == true)
            precondition(menu.item(withTitle: "Check for Updates…") == nil)
        }
        print("PASS: self-updates require a configured release and development builds offer GitHub Releases")
    }

    @MainActor static func testTransferHistory() {
        testHistoryTransitions()
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let location = TorrentLocationFlow()
        store.state.torrents = [
            Torrent(id: 1, name: "One", state: "downloading"),
            Torrent(id: 2, name: "Two", state: "paused"),
            Torrent(id: 3, name: "Three", state: "seeding")
        ]
        func context() -> LibraryCommandContext {
            TransferSnapshot(store: store, controls: controls, location: location).context
        }
        func record() {
            controls.recordVisit(TransferVisit(store: store, controls: controls), store: store)
        }
        func select(_ id: Int, _ tab: TransferTab) {
            controls.restorePrimary(id, tab: tab, store: store)
            record()
        }
        func check(_ id: Int, _ tab: TransferTab) {
            precondition(store.state.selectedTorrentId == id && store.state.detailTab == tab.rawValue)
            precondition(controls.selected == [id])
            record() // The restored SwiftUI selection must not fork history.
        }
        select(1, .overview)
        precondition(controls.directions.isEmpty)
        let first = context()
        let initialToolbar = LibrarySummary(first, total: 3)
        select(1, .peers)
        let withBack = LibrarySummary(context(), total: 3)
        precondition(initialToolbar != withBack && withBack.directions == [.back])
        context().navigate(.back)
        let withForward = LibrarySummary(context(), total: 3)
        precondition(withForward != withBack && withForward.directions == [.forward])
        first.navigate(.forward)
        check(1, .peers)
        select(2, .peers)
        let current = context()
        precondition(current.canNavigate(.back) && !current.canNavigate(.forward))
        store.state.torrents[0].uploadRate += 512
        controls.sort(by: .speed)
        controls.query = "T"
        record()
        controls.query = "Two"
        record()
        precondition(controls.history.count == 3)
        current.navigate(.back)
        check(1, .peers)
        precondition(context().canNavigate(.forward) && controls.query.isEmpty)
        current.navigate(.back) // The retained toolbar uses live history.
        check(1, .overview)
        precondition(!context().canNavigate(.back) && first != context())
        current.navigate(.forward)
        current.navigate(.forward)
        check(2, .peers)
        precondition(controls.query == "Two" && !context().canNavigate(.forward))
        current.navigate(.back)
        select(1, .files)
        precondition(!context().canNavigate(.forward))
        controls.filter = .downloading
        record()
        controls.clearFilters()
        select(2, .trackers)
        store.state.torrents[0].state = "seeding"
        context().navigate(.back)
        check(1, .files)
        precondition(controls.filter == .all && context().canNavigate(.forward))
        context().navigate(.forward)
        check(2, .trackers)
        controls.tableLayout = true
        controls.presentation = .split
        record()
        select(3, .overview)
        controls.presentation = .detail
        select(3, .pieces)
        store.state.torrents.removeAll { $0.id == 2 }
        controls.pruneVisits(store: store)
        context().navigate(.back)
        check(3, .overview)
        precondition(controls.presentation == .split)
        context().navigate(.back)
        check(1, .files)
        store.state.showAddTorrent = true
        precondition(!context().canNavigate(.forward))
        context().navigate(.forward)
        check(1, .files)
        store.state.showAddTorrent = false
        for i in 0...TransferHistory.limit + 8 { select(3, i.isMultiple(of: 2) ? .peers : .files) }
        precondition(controls.history.count == TransferHistory.limit)
        // Hold the original menu and simulate a delayed SwiftUI callback.
        let stale = TransferVisit(store: store, controls: controls)
        controls.restorePrimary(1, tab: .trackers, store: store)
        current.navigate(.back)
        check(stale.id, stale.tab)
        current.navigate(.forward)
        controls.recordVisit(stale, store: store)
        check(1, .trackers)
        precondition(!controls.directions.contains(.forward))

        controls.history = TransferHistory()
        controls.tableLayout = false
        store.state.torrents = [
            Torrent(id: 1, name: "One", state: "downloading", tags: "ISOs"),
            Torrent(id: 2, name: "Two", state: "paused"),
            Torrent(id: 3, name: "Three", state: "seeding")
        ]
        controls.group = .tag("ISOs")
        controls.filter = .downloading
        controls.query = "One"
        select(1, .pieces)
        controls.clearFilters()
        select(2, .files)
        select(3, .peers)
        current.navigate(.back)
        check(2, .files)
        // The middle torrent disappears, and an unrelated replacement arrives
        // in the same patch. The old forward path must survive the replacement.
        store.state.torrents[1] = Torrent(id: 4, name: "Four", state: "checking")
        select(4, .overview)
        precondition(controls.directions == [.back, .forward])
        current.navigate(.forward)
        check(3, .peers)
        store.state.torrents[0].tags = ""
        store.state.torrents[0].state = "seeding"
        current.navigate(.back)
        check(4, .overview)
        current.navigate(.back)
        check(1, .pieces)
        precondition(controls.group == .all && controls.filter == .all && controls.query == "One")
        // If a former filter now resolves to the same page, skip it in one press.
        controls.clearFilters()
        select(4, .overview)
        controls.filter = .seeding
        select(3, .peers)
        controls.clearFilters()
        record()
        store.state.torrents[2].state = "paused"
        current.navigate(.back)
        check(4, .overview)
        current.navigate(.forward)
        check(3, .peers)
        precondition(!controls.directions.contains(.forward))
        store.state.torrents = []
        controls.pruneVisits(store: store)
        current.navigate(.back)
        precondition(controls.history.count == 0 && controls.directions.isEmpty)
        // A live status update can make the current row disappear while
        // browsing history. Reconciliation must not fork the forward path.
        store.state.torrents = [
            Torrent(id: 5, name: "Five", state: "downloading"),
            Torrent(id: 6, name: "Six", state: "seeding")
        ]
        controls.clearFilters()
        select(5, .overview)
        controls.filter = .downloading
        select(5, .pieces)
        controls.clearFilters()
        select(6, .files)
        current.navigate(.back)
        check(5, .pieces)
        store.state.torrents[0].state = "seeding"
        let hidden = TransferSnapshot(store: store, controls: controls, location: location).selection
        precondition(hidden.hidden)
        controls.reconcile(hidden, store: store)
        record()
        precondition(controls.directions == [.back, .forward], "A live filter change discarded Forward")
        current.navigate(.forward)
        check(6, .files)
        current.navigate(.back)
        precondition(store.state.selectedTorrentId == -1 && controls.filter == .downloading)
        current.navigate(.back)
        check(5, .overview)
        // A deliberate filter change is a new choice even if the same row
        // disappears. It must still abandon the old forward path.
        controls.filter = .paused
        controls.reconcile(TransferSnapshot(store: store, controls: controls, location: location).selection,
                           store: store)
        record()
        precondition(controls.directions == [.back])
        print("PASS: Back and Forward preserve tabs, filters and layout, skip deleted transfers and ignore live sorting")
    }

    // Compare the two stacks against a separate, linear timeline on every
    // operation. A fixed seed keeps any failure reproducible in CI.
    @MainActor static func testHistoryTransitions() {
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        var candidates: [TransferVisit] = []
        for id in 0...12 {
            store.state.selectedTorrentId = id
            for tab in TransferTab.allCases {
                store.state.detailTab = tab.rawValue
                candidates.append(TransferVisit(store: store, controls: controls))
            }
        }
        var seed: UInt64 = 0x5EED
        func draw(_ count: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 32) % count
        }
        var history = TransferHistory()
        var timeline: [TransferVisit] = []
        var cursor = -1
        for step in 0..<30_000 {
            switch draw(20) {
            case 0...12:
                let back = draw(5) < 3
                let next = cursor + (back ? -1 : 1)
                let expected = timeline.indices.contains(next) ? timeline[next] : nil
                if expected != nil { cursor = next }
                precondition(history.move(back ? .back : .forward) == expected, "Move at \(step)")
            case 13 where cursor >= 0:
                let removed = draw(13)
                if removed == timeline[cursor].id { continue }
                var ids = Set(0...12)
                ids.remove(removed)
                history.prune(keeping: ids)
                var next: [TransferVisit] = []
                let previous = cursor
                for (i, visit) in timeline.enumerated() where visit.id != removed {
                    if next.last != visit { next.append(visit) }
                    if i == previous { cursor = next.count - 1 }
                }
                timeline = next
            default:
                let visit = candidates[draw(candidates.count)]
                history.record(visit)
                if cursor < 0 || timeline[cursor] != visit {
                    timeline = Array(timeline.prefix(cursor + 1))
                    timeline.append(visit)
                    if timeline.count > TransferHistory.limit { timeline.removeFirst() }
                    cursor = timeline.count - 1
                }
            }
            precondition(history.count == timeline.count && history.count <= TransferHistory.limit)
            precondition(history.current == (cursor < 0 ? nil : timeline[cursor]), "Visit at \(step)")
            precondition(history.directions.contains(.back) == (cursor > 0))
            precondition(history.directions.contains(.forward) == (cursor + 1 < timeline.count))
        }
        print("PASS: 30000 deterministic navigation operations match an independent timeline")
    }

    @MainActor static func testTransferMenus() {
        testTransferHistory()
        testUpdateMenu()
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let location = TorrentLocationFlow()
        var a = Torrent(id: 12, name: "One", state: "downloading", pieceCount: 12)
        a.tags = "Linux"
        a.downloadLimit = 1024
        var b = Torrent(id: 15, name: "Two", state: "paused")
        b.queuePriority = "first"
        b.uploadLimit = 256
        store.state.torrents = [a, b]
        store.state.selectedTorrentId = a.id
        func context() -> LibraryCommandContext {
            TransferSnapshot(store: store, controls: controls, location: location).context
        }
        // SwiftUI keeps the toolbar's binding when it rebuilds the split
        // view. Reuse it for each press, including after a View menu action.
        let columns = store.libraryColumnVisibility
        func clickSidebar() {
            let labelChanged = DispatchSemaphore(value: 0)
            let previous = withObservationTracking {
                columns.wrappedValue
            } onChange: {
                labelChanged.signal()
            }
            let next: NavigationSplitViewVisibility = previous == .detailOnly ? .all : .detailOnly
            columns.wrappedValue = next
            columns.wrappedValue = next // AppKit can echo the same visibility.
            precondition(labelChanged.wait(timeout: .now()) == .success)
            precondition(columns.wrappedValue == next && context().sidebarVisible == (next == .all))
        }
        clickSidebar()
        store.state.torrents[0].downloadRate += 4096
        clickSidebar()
        precondition(store.state.sidebarVisible)
        store.send(.toggleSidebar)
        clickSidebar()
        precondition(store.state.sidebarVisible)
        print("PASS: one sidebar button hides and reopens after live updates and View menu changes")
        let initial = context()
        for tab in TransferTab.allCases {
            context().show(tab)
            precondition(context().activeTab == tab)
        }
        controls.tableLayout = true
        controls.presentation = .list
        precondition(context().activeTab == nil)
        context().show(.pieces)
        precondition(context().activeTab == .pieces && controls.presentation == .split)
        precondition(initial != context())
        controls.tableLayout = false

        // Verify the menu items AppKit receives, including their state.
        // A label image in SwiftUI alone does not set a native checkmark.
        if #available(macOS 14.4, *) {
            func menu<V: View>(_ root: V) -> NSMenu {
                let result = NSHostingMenu(rootView: root)
                result.update()
                result.delegate?.menuNeedsUpdate?(result)
                return result
            }
            func choose(_ menu: NSMenu, _ title: String) {
                let index = menu.indexOfItem(withTitle: title)
                precondition(index >= 0 && menu.items[index].isEnabled, "Unavailable command \(title)")
                menu.performActionForItem(at: index)
            }
            func sort() -> NSMenu {
                menu(LibrarySortCommands(controls: controls, order: controls.order, reversed: controls.reversed,
                                         compactRows: controls.compactRows).pickerStyle(.inline))
            }
            func checked(_ menu: NSMenu) -> Set<String> {
                Set(menu.items.filter { $0.state == .on }.map(\.title))
            }
            for order in LibraryOrder.allCases {
                choose(sort(), order.rawValue)
                precondition(controls.order == order && checked(sort()) == [order.rawValue])
            }
            choose(sort(), "Reverse Order")
            choose(sort(), "Compact Rows")
            store.state.torrents[0].downloadRate += 4096
            precondition(checked(sort()) == ["Tags", "Reverse Order", "Compact Rows"])
            choose(sort(), "Tags")
            precondition(controls.reversed && controls.compactRows)
            choose(sort(), "Reverse Order")
            precondition(checked(sort()) == ["Tags", "Compact Rows"])
            choose(sort(), "Compact Rows")
            precondition(checked(sort()) == ["Tags"])
            controls.sort(by: .queue)
            func groups() -> NSMenu {
                menu(LibraryGroupPicker(controls: controls, selected: controls.group, labels: ["Linux"])
                    .pickerStyle(.inline))
            }
            for title in ["Linux", "Untagged", "All Groups"] {
                choose(groups(), title)
                precondition(checked(groups()) == [title])
            }
            for filter in LibraryFilter.allCases {
                func status() -> NSMenu {
                    menu(LibraryStatusPicker(controls: controls, selected: controls.filter, total: 2,
                                             counts: controls.index.stateCounts).pickerStyle(.inline))
                }
                let candidate = status().items.first { $0.title.hasPrefix(filter.rawValue + " (") }!
                choose(status(), candidate.title)
                precondition(controls.filter == filter && checked(status()) == [candidate.title])
            }
            controls.clearFilters()
            controls.sort(by: .speed, reversed: true)
            let single = menu(context().selectedCommands)
            let priority = single.item(withTitle: "Queue Priority")!.submenu!
            let tags = single.item(withTitle: "Tags")!.submenu!
            priority.update()
            tags.update()
            precondition(checked(priority) == ["Normal"] && checked(tags) == ["Linux"])
            choose(priority, "Finish First")
            precondition(store.state.libraryOperation == "priority" && store.state.libraryValue == "first")
            precondition(controls.order == .speed && controls.reversed)
            controls.sort(by: .queue)
            choose(tags, "Linux")
            precondition(store.state.libraryOperation == "removeTag" && store.state.libraryIds == "12")
            controls.select([a.id, b.id], rows: context().rows, store: store)
            let batch = menu(context().selectedCommands)
            let priorities = batch.item(withTitle: "Queue Priority")!.submenu!
            let labels = batch.item(withTitle: "Tags")!.submenu!
            priorities.update()
            labels.update()
            precondition(priorities.item(withTitle: "Normal")?.state == .mixed)
            precondition(priorities.item(withTitle: "Finish First")?.state == .mixed)
            precondition(labels.item(withTitle: "Linux")?.state == .mixed)
            choose(labels, "Linux")
            precondition(store.state.libraryIds == "12,15" && store.state.libraryOperation == "addTag")
            controls.select([a.id], rows: context().rows, store: store)
            print("PASS: native sort, filter, tag and priority choices expose current and mixed states")
        }
        for state in ["pausing", "removing"] {
            store.state.torrents[0].pendingAction = state
            let busy = context()
            precondition(!busy.canPause && !busy.canPauseAll && !busy.canRemove)
            let commands = busy.selectedCommands.items
            precondition(!commands.contains { $0.title == "Pause" || $0.title == "Verify Data" })
            precondition(commands.first { $0.title == "Transfer Limits…" }?.enabled == false)
        }
        store.state.torrents[0].pendingAction = ""
        precondition(context().canPause && context().canPauseAll && context().canRemove)
        var state = store.state
        _ = guiReduce(state: &state, action: .showRemoveConfirm(torrentId: a.id))
        _ = guiReduce(state: &state, action: .copyMagnetLink(torrentId: b.id))
        precondition(state.actionTorrentId == b.id && state.removalTargetId == a.id)
        _ = guiReduce(state: &state, action: .confirmRemove)
        precondition(state.actionTorrentId == a.id && state.removalTargetId == -1 && !state.removeDeleteFiles)
        print("PASS: pending transfer commands, active detail tab and removal target stay consistent")

        // Construct the panel without bringing a window to the front.
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        func editor(_ rows: [Torrent]) -> TransferLimitsPanel {
            TransferLimitsPanel.editor(rows, store: store, controls: controls, parent: parent)
        }
        let oldOperation = store.state.libraryOperation
        let canceled = editor([a])
        precondition(canceled === editor([a]))
        canceled.panel.close()
        precondition(controls.limitPanels.isEmpty && store.state.libraryOperation == oldOperation)
        precondition(!canceled.apply("{}"))
        var draft = TransferLimitDraft([a])
        precondition(draft.edits(since: draft) == nil)
        draft.download = "80"
        let payload = draft.edits(since: TransferLimitDraft([a]))!
        let values = try! JSONSerialization.jsonObject(with: Data(payload.utf8)) as! [String: Int]
        precondition(values == ["downloadLimit": 80])
        let opened = editor([a])
        store.state.selectedTorrentId = b.id
        store.state.torrents[0].uploadRate += 2048
        precondition(opened.apply(payload))
        precondition(store.state.libraryOperation == "limits" && store.state.libraryIds == "12")
        precondition(store.state.libraryValue == payload && controls.limitPanels.isEmpty)
        let batch = editor([a, b])
        precondition(batch === editor([b, a]))
        store.state.torrents.removeFirst()
        precondition(!batch.apply(payload) && store.state.libraryIds == "12")
        parent.close()
        precondition(controls.limitPanels.isEmpty)
        print("PASS: Transfer Limits closes on cancel and apply, preserves unrelated fields and rejects stale batches")
    }
}
