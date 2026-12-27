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

    @MainActor static func testTransferMenus() {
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
