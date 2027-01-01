import AppKit
import SwiftUI

extension TorrentLibraryTests {
    @MainActor static func testSmartCollectionsAndPalette() {
        testCollectionPredicates()
        testCollectionNavigation()
        testPaletteActions()
        testCollectionIndexTransitions()
        testIndexedProjection()
        testPaletteTransitions()
        testNativeCollectionTransitions()
        testCollapsedSidebar()
        testWorkspacePaneReuse()
        testNetworkPopover()
        testLargeMenuBatch()
        testReviewedTransfers()
        testRemovalSheetInterruption()
        testAddSheetTransitions()
        testNavigationTransitions()
        testClosedLibraryCommands()
    }

    @MainActor private static func testWorkspacePaneReuse() {
        defer { LibraryRowTransition.clear() }
        let store = GUIStore()
        let host = TransferPanes.Container(frame: NSRect(x: 0, y: 0, width: 660, height: 310))
        var rows = [Torrent(id: 1, name: "Other"), Torrent(id: 2, name: "Active", state: "downloading")]
        var files = [TorrentFile(path: "Example.iso")]
        var peers = [PeerInfo(address: "192.0.2.1:1234")]
        var report = "before"
        let trackers = [TrackerInfo(status: "pending")]
        func pane(_ tab: TransferTab, dark: Bool = false) -> TransferPanes {
            TransferPanes(store: store, tab: tab.rawValue, isDark: dark, selectedID: 2, torrents: rows,
                          files: files, peers: peers, trackers: trackers, exchange: report)
        }
        func show(_ tab: TransferTab, dark: Bool = false) -> NSHostingView<TransferPanes.Pane> {
            host.present(pane(tab, dark: dark))
            let visible = host.subviews.filter { !$0.isHidden }
            precondition(visible.count == 1)
            let active = visible[0] as! NSHostingView<TransferPanes.Pane>
            precondition(active.rootView.tab == tab && active.rootView.isDark == dark)
            return active
        }
        let original = pane(.files)
        var prior = rows
        rows[0].downloadRate = 50
        LibraryRowTransition.record(from: prior, to: rows, indices: [0])
        precondition(original == pane(.files))
        let before = pane(.files)
        prior = rows
        rows[1].protocolPexEnabled = true
        LibraryRowTransition.record(from: prior, to: rows, indices: [1])
        precondition(before != pane(.files) && original != pane(.files), "A skipped patch still needs a full comparison")

        let fileHost = show(.files), peerHost = show(.peers), trackerHost = show(.trackers)
        precondition(fileHost.rootView.rows.hasSameInputs(as: pane(.files).rows(for: .files)))
        precondition(peerHost.rootView.rows.files.isEmpty && peerHost.rootView.rows.trackers.isEmpty)
        for _ in 0..<20 {
            precondition(show(.files) === fileHost && show(.peers) === peerHost && show(.trackers) === trackerHost)
        }
        files[0].progress = 0.75
        peers[0].downloadRate = 1024
        report = "after"
        precondition(show(.trackers).rootView.rows.exchange == report)
        precondition(fileHost.rootView.rows.files[0].progress != 0.75 && peerHost.rootView.rows.peers[0].downloadRate != 1024)
        precondition(show(.peers, dark: true) === peerHost && peerHost.rootView.rows.peers[0].downloadRate == 1024)
        precondition(show(.files) === fileHost && fileHost.rootView.rows.files[0].progress == 0.75)
        rows[1] = Torrent(id: 2, name: "Replacement", infoHash: "different")
        let replacement = show(.files)
        precondition(replacement !== fileHost && replacement.rootView.rows.torrent == rows[1])
        precondition(peerHost.superview == nil && trackerHost.superview == nil)
        precondition(show(.peers) !== peerHost && show(.files) === replacement)
        for tab in [TransferTab.overview, .pieces] {
            precondition(pane(tab).rows(for: tab).torrent == rows[1])
            let previous = show(.files)
            let observer = show(tab)
            let cachedRate = rows[1].uploadRate
            _ = show(.files)
            rows[1].uploadRate += 512
            precondition(observer.rootView.rows.torrent?.uploadRate == cachedRate)
            precondition(show(tab) === observer && observer.rootView.rows.torrent == rows[1])
            rows[1].addedDate += "!"
            let fresh = show(.files)
            precondition(fresh !== previous && fresh.rootView.rows.torrent == rows[1])
            precondition(observer.superview == nil && show(tab) !== observer,
                         "A replacement torrent must not inherit the previous pane’s state")
            precondition(show(.files) === fresh)
        }
        print("PASS: unchanged pane hosts survive repeated visits and hidden rows refresh only on return")
    }

    @MainActor private static func testNetworkPopover() {
        let store = GUIStore()
        store.state.natProtocol = "Disabled"
        let button = TransferNetworkButton(store: store, isDark: false)
        // SwiftUI can ask for content with the button's pre-click state.
        // Even a new library with no nodes must have a visible network panel.
        let empty = NSHostingView(rootView: button.details).fittingSize
        precondition(empty.width > 0 && empty.height > 0)

        store.state.statusDhtNodes = 236
        let summary = TransferNetworkButton.Summary(store.state)
        store.state.torrents = [Torrent(id: 2, name: "DHT only", state: "seeding", protocolDhtEnabled: true)]
        store.state.selectedTorrentId = 2
        store.state.natExternalIp = "192.0.2.20"
        precondition(summary == TransferNetworkButton.Summary(store.state))
        let active = NSHostingView(rootView: button.details).fittingSize
        precondition(active.height > empty.height)
        store.state.torrents[0].state = "paused"
        precondition(NSHostingView(rootView: button.details).fittingSize.height == empty.height)
        store.state.statusDhtNodes += 1
        precondition(summary != TransferNetworkButton.Summary(store.state))
        print("PASS: network popover has content on first open and shows active DHT-only transfers")
    }

    private static func testCollectionPredicates() {
        let base = SmartCollection(name: "  Archive ", status: .seeding, traffic: .quiet,
                                   availability: .below, copies: 2, folder: "/Volumes/Media/./Archive/",
                                   ratio: .atLeast, threshold: 1.5, lastTransfer: .inactive, duration: 2, unit: .hours)
        let saved = base.normalized!
        precondition(saved.name == "Archive" && saved.folder == "/Volumes/Media/Archive")
        let row = Torrent(id: 12, name: "One", state: "seeding", seedCount: 220, ratio: 1.5,
                          downloadDir: "/Volumes/Media/Archive/Images", lastActivityAt: 100, observedCopies: 1)
        var live = [row]
        var index = LibraryIndex()
        func rows(_ now: Double) -> [LibraryIndex.Row] {
            index.rows(live, order: .queue, query: "", filter: .all, collection: saved, now: now)
        }
        precondition(rows(7_299).isEmpty && index.nextCollectionChange == 7_300)
        precondition(rows(7_300).map(\.id) == [12] && index.nextCollectionChange == nil)
        precondition(rows(7_200).isEmpty, "A backwards wall-clock change must invalidate membership")
        let hit = rows(7_300)
        precondition(index.matchingCount(saved) == 1 && LibraryIndex.sharesStorage(hit, rows(7_300)))
        live[0].ratio = 1.9
        live[0].seedCount = 0
        live[0].observedCopies = 0
        precondition(LibraryIndex.sharesStorage(hit, rows(7_301)))
        live[0].observedCopies = -1
        precondition(rows(7_301).isEmpty, "Missing observations are distinct from zero other copies")
        precondition(SmartCollection(name: "Unknown", availability: .unknown).matches(live[0]))
        live[0].observedCopies = 2
        precondition(rows(7_301).isEmpty)
        live[0].observedCopies = 1
        live[0].downloadDir = "/Volumes/Media/Archive2"
        precondition(rows(7_301).isEmpty, "A similarly named sibling is outside the chosen folder")
        var checked: [String: Bool] = [:]
        let location = SmartCollection(name: "Drive", folder: saved.folder)
        for item in [row, live[0], row, live[0]] {
            precondition(location.matches(item, now: 7_301, folders: &checked) == location.matches(item))
        }
        precondition(checked.count == 2 && checked[row.downloadDir] == true && checked[live[0].downloadDir] == false)
        live[0].downloadDir = "/Volumes/Media/Archive"
        precondition(rows(7_301).count == 1)
        live[0].downloadRate = 1
        precondition(rows(7_301).isEmpty)
        live[0].downloadRate = 0
        live[0].ratio = 1.4
        precondition(rows(7_301).isEmpty)
        live[0].ratio = 2
        live[0].state = "paused"
        precondition(rows(7_301).isEmpty)
        live[0] = row
        live[0].lastActivityAt = 0
        precondition(rows(7_301).isEmpty)
        precondition(SmartCollection(name: "Unknown", lastTransfer: .never).matches(live[0]))
        live[0].lastActivityAt = 200
        precondition(rows(7_301).isEmpty && index.nextCollectionChange == 7_400)
        live[0].lastActivityAt = 500
        precondition(rows(7_400).isEmpty && index.nextCollectionChange == 7_700)
        precondition(rows(7_700).map(\.id) == [12])
        var either = SmartCollection(name: "Recent or sending", matchAny: true, traffic: .sending,
                                     lastTransfer: .within, duration: 1, unit: .minutes)
        precondition(either.matches(row, now: 159) && !either.matches(row, now: 160))
        live[0].uploadRate = 12
        precondition(either.matches(live[0], now: 890))
        either.matchAny = false
        precondition(!either.matches(live[0], now: 890))
        precondition(either.matches(live[0], now: 520))
        precondition(SmartCollection(name: "No criteria").normalized == nil)
        precondition(SmartCollection(name: "Bad ratio", ratio: .below, threshold: .nan).normalized == nil)
        precondition(SmartCollection(name: "Bad path", folder: "https://example.invalid").normalized == nil)
        precondition(SmartCollection(name: "magnet:?xt=private", status: .paused).normalized == nil)
        var duplicate = either
        duplicate.id = saved.id
        precondition(SmartCollection.decode(try! JSONEncoder().encode([saved, duplicate])) == nil)
        duplicate.id = UUID()
        duplicate.name = "ARCHIVE"
        precondition(SmartCollection.validated([saved, duplicate]) == nil)
        precondition(SmartCollection.decode(Data([0x0])) == nil)
        print("PASS: saved collection predicates handle unknown copies, path boundaries and idle clock changes")
    }

    @MainActor private static func testCollectionNavigation() {
        let suite = "Swell.collections.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = TorrentLibraryControls(defaults: defaults)
        let starters = fresh.smartCollections
        precondition(starters.count == 3 && starters == SmartCollection.load(defaults))
        precondition(defaults.object(forKey: SmartCollection.storageKey) == nil)
        var row = Torrent(id: 7, name: "Sample", state: "downloading", downloadRate: 123)
        precondition(starters.filter { $0.matches(row) } == [starters[0]])
        row.downloadRate = 0
        precondition(starters.filter { $0.matches(row) } == [starters[1]])
        row.state = "seeding"
        row.observedCopies = -1
        precondition(!starters[2].matches(row))
        row.observedCopies = 0
        precondition(starters.filter { $0.matches(row) } == [starters[2]])
        row.observedCopies = 1
        precondition(!starters[2].matches(row))
        precondition(fresh.setSmartCollections([]))
        precondition(TorrentLibraryControls(defaults: defaults).smartCollections.isEmpty)
        defaults.set(Data([0]), forKey: SmartCollection.storageKey)
        precondition(SmartCollection.load(defaults).isEmpty)
        let first = SmartCollection(name: "Seeding", status: .seeding)
        var second = SmartCollection(name: "Busy", traffic: .active)
        TorrentLibraryControls(defaults: defaults).setSmartCollections([first, second])
        let controls = TorrentLibraryControls(defaults: defaults)
        precondition(controls.smartCollections == [first, second])
        let store = GUIStore()
        let location = TorrentLocationFlow()
        store.state.torrents = [
            Torrent(id: 11, name: "First", state: "seeding", uploadRate: 100, tags: "Linux"),
            Torrent(id: 12, name: "Second", state: "paused"),
            Torrent(id: 13, name: "Third", state: "downloading")
        ]
        func context() -> LibraryCommandContext {
            TransferSnapshot(store: store, controls: controls, location: location).context
        }
        func record() { controls.recordVisit(TransferVisit(store: store, controls: controls), store: store) }
        if #available(macOS 14.4, *) {
            func menu() -> NSMenu {
                let host = NSHostingMenu(rootView: LibraryFilterCommands(context: context()))
                host.update()
                host.delegate?.menuNeedsUpdate?(host)
                guard let menu = host.item(withTitle: "Smart Collections")?.submenu else {
                    preconditionFailure("Missing Smart Collections submenu")
                }
                menu.update()
                menu.delegate?.menuNeedsUpdate?(menu)
                return menu
            }
            let initial = menu()
            let position = initial.indexOfItem(withTitle: first.name)
            precondition(position >= 0)
            initial.performActionForItem(at: position)
            precondition(controls.collectionID == first.id && menu().item(withTitle: first.name)?.state == .on)
            let current = menu()
            let edit = current.indexOfItem(withTitle: "Edit “\(first.name)”…")
            precondition(edit >= 0)
            current.performActionForItem(at: edit)
            precondition(controls.collectionEditor?.id == first.id)
            controls.collectionEditor = nil
            controls.clearFilters()
        }
        controls.restorePrimary(11, tab: .trackers, store: store)
        controls.showCollection(first.id)
        record()
        let original = context()
        precondition(original.isFiltered && !original.canReorder && original.rows.map(\.id) == [11])
        controls.showCollection(second.id)
        record()
        let active = context()
        precondition(active != original && active.rows.map(\.id) == original.rows.map(\.id))
        precondition(LibrarySummary(original, total: 3) != LibrarySummary(active, total: 3))
        store.state.torrents[0].uploadRate += 8
        precondition(active == context(), "Live traffic must not invalidate an unchanged menu")
        second.name = "Sending or receiving"
        controls.setSmartCollections([second, first])
        precondition(context() != active && controls.activeCollection?.name == second.name)
        original.navigate(.back)
        precondition(controls.collectionID == first.id)
        original.navigate(.forward)
        precondition(controls.collectionID == second.id)
        controls.group = .tag("Linux")
        controls.query = "Fir"
        record()
        controls.revealTransfer(12, store: store)
        record()
        precondition(!context().isFiltered && store.state.selectedTorrentId == 12)
        precondition(context().activeTab == .trackers)
        context().navigate(.back)
        precondition(controls.collectionID == second.id && controls.group == .tag("Linux") && controls.query == "Fir")
        context().navigate(.forward)
        store.state.torrents[0].uploadRate = 0
        context().navigate(.back)
        precondition(controls.collectionID == nil && controls.group == .tag("Linux") && controls.query == "Fir")
        controls.clearFilters()
        controls.showCollection(first.id)
        let retained = context()
        store.state.torrents[0].state = "paused"
        store.state.torrents[2].state = "seeding"
        retained.selectAll()
        precondition(controls.selected == [13], "Select All must resolve the latest matching IDs")
        controls.setSmartCollections([second])
        precondition(!context().isFiltered && context().canReorder)
        precondition(TorrentLibraryControls(defaults: defaults).smartCollections == [second])
        controls.collectionEditor = second
        precondition(!context().canPresent)
        context().openCommandPalette()
        precondition(!controls.showCommandPalette)
        controls.collectionEditor = nil
        print("PASS: saved collection identity, navigation, live selection and menu permissions")
    }

    @MainActor private static func testPaletteActions() {
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let location = TorrentLocationFlow()
        store.state.torrents = [
            Torrent(id: 2, name: "Linux image", infoHash: String(repeating: "a", count: 40),
                    state: "downloading", pieceCount: 32, tags: "System"),
            Torrent(id: 3, name: "Other image", infoHash: String(repeating: "b", count: 40), state: "paused")
        ]
        let active = SmartCollection(name: "Active downloads", status: .downloading)
        controls.setSmartCollections([active])
        controls.showCollection(active.id)
        controls.tableLayout = true
        controls.presentation = .list
        controls.restorePrimary(2, tab: .overview, store: store)
        func context() -> LibraryCommandContext {
            TransferSnapshot(store: store, controls: controls, location: location).context
        }
        let beforeProfile = context()
        store.state.bandwidthState = """
            {"selected":"automatic","current":"automatic","pauseUntil":0,"limitUntil":0,
             "downloadBps":0,"uploadBps":0,"choices":[{"key":"balanced","name":"Balanced","download":8192,"upload":1024}]}
            """
        precondition(beforeProfile != context())
        store.state.undoTitle = "Priority Change"
        store.state.undoRevision = 41
        let retained = context()
        retained.openCommandPalette()
        let catalog = controls.commandPalette!
        precondition(!context().canPresent)
        retained.openCommandPalette()
        precondition(controls.commandPalette?.id == catalog.id)
        func entry(_ title: String) -> CommandPaletteCatalog.Entry {
            guard let item = catalog.entries.first(where: { $0.title == title }) else {
                preconditionFailure("Missing palette command \(title)")
            }
            return item
        }
        precondition(catalog.matching(" IMAGE other ").map(\.title) == ["Other image"])
        precondition(catalog.matching("BBBBBBBB").map(\.title) == ["Other image"])
        precondition(catalog.matching("peers").first?.title == "Peers")
        precondition(catalog.matching("eject drives").first?.title == "Manage Drives…")
        precondition(catalog.matching("balanced").first?.title == "Balanced")
        precondition(catalog.matching("AA1-missing").isEmpty)
        let international = GUIStore()
        international.state.torrents = [
            Torrent(id: 1, name: "Cafe\u{301} backup", infoHash: "ABCD1234567", state: "seeding"),
            Torrent(id: 2, name: "Sample backup", infoHash: "ABCD1234568", state: "paused"),
        ]
        let translated = CommandPaletteCatalog(TransferSnapshot(store: international,
            controls: TorrentLibraryControls(), location: TorrentLocationFlow()).context)
        precondition(translated.matching("CAFÉ abcd").map(\.title) == ["Café backup"])
        precondition(translated.matching("sample · paused").map(\.title) == ["Sample backup"])
        precondition(translated.matching("paused 4568 sample").map(\.title) == ["Sample backup"])
        precondition(!entry("Peers").perform(in: retained))
        controls.dismissPalette(catalog.id)
        precondition(!context().canPresent && controls.commandPalette == nil)
        precondition(controls.finishPalette(catalog.id) == nil && context().canPresent)
        precondition(entry("Undo Priority Change").perform(in: retained))
        precondition(store.state.libraryOperation == "undo" && store.state.libraryValue == "41")
        store.state.undoRevision += 1
        precondition(retained != context() && !entry("Undo Priority Change").perform(in: retained))
        let opened = DispatchSemaphore(value: 0)
        let observer = NotificationCenter.default.addObserver(forName: .torrentManageDrives, object: nil, queue: nil) { _ in
            opened.signal()
        }
        precondition(entry("Manage Drives…").perform(in: retained) && opened.wait(timeout: .now()) == .success)
        NotificationCenter.default.removeObserver(observer)
        precondition(entry("Balanced").perform(in: retained) && store.state.libraryOperation == "profile")
        let timed = catalog.entries.filter { $0.title == "Balanced · For 15 Minutes" }
        precondition(timed.count == 2 && timed[0].category != timed[1].category)
        precondition(timed[0].perform(in: retained) && store.state.libraryOperation == "temporary")
        precondition(timed[1].perform(in: retained) && store.state.libraryOperation == "temporaryAll")
        precondition(entry("Peers").perform(in: retained))
        precondition(controls.presentation == .split && context().activeTab == .peers)
        precondition(entry("Finish First").perform(in: retained))
        precondition(store.state.libraryOperation == "priority" && store.state.libraryIds == "2")
        precondition(entry("Remove Tag “System”").perform(in: retained))
        precondition(store.state.libraryOperation == "removeTag" && store.state.libraryValue == "System")
        store.state.torrents[0].tags = ""
        precondition(!entry("Remove Tag “System”").perform(in: retained))
        store.state.torrents[0].pendingAction = "pausing"
        precondition(!entry("Pause").perform(in: retained))
        store.state.torrents[0].pendingAction = ""
        precondition(entry("Other image").perform(in: retained))
        precondition(store.state.selectedTorrentId == 3 && context().activeTab == .peers && controls.collectionID == nil)
        precondition(!entry("Remove…").perform(in: retained) && !store.state.showRemoveConfirm)
        store.state.torrents[1].infoHash = "changed"
        precondition(!entry("Other image").perform(in: retained))
        precondition(entry(active.name).perform(in: retained) && controls.collectionID == active.id)
        controls.setSmartCollections([])
        precondition(!entry(active.name).perform(in: retained))
        store.state.showSettings = true
        precondition(!entry("Search Torrents…").perform(in: retained) && !controls.showSearch)
        store.state.showSettings = false
        precondition(entry("Search Torrents…").perform(in: retained) && controls.showSearch)
        controls.showSearch = false
        testMountedPalette(catalog)
        print("PASS: command palette finds transfers, invokes current menu actions and declines stale selections")
    }

    @MainActor private static func testMountedPalette(_ catalog: CommandPaletteCatalog) {
        var choice: String?
        var canceled = false
        let host = NSHostingView(rootView: CommandPalette(catalog: catalog) { entry in
            choice = entry?.title
            canceled = entry == nil
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 550, height: 448),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        func find(_ view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            for child in view.subviews {
                if let field = find(child) { return field }
            }
            return nil
        }
        host.layoutSubtreeIfNeeded()
        guard let field = find(host), let handler = field.delegate as? TorrentQueryField.Coordinator else {
            preconditionFailure("Missing native palette search")
        }
        precondition(field.maximumRecents == 0 && field.recentsAutosaveName == nil)
        field.stringValue = "image"
        handler.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        let editor = NSTextView()
        func send(_ selector: Selector) { precondition(handler.control(field, textView: editor, doCommandBy: selector)) }
        send(#selector(NSResponder.moveDown(_:)))
        send(#selector(NSResponder.insertNewline(_:)))
        precondition(choice == "Other image")
        send(#selector(NSResponder.moveUp(_:)))
        send(#selector(NSResponder.insertNewline(_:)))
        precondition(choice == "Linux image")
        send(#selector(NSResponder.cancelOperation(_:)))
        precondition(canceled)
    }
}

extension TorrentLibraryTests {
    private struct CollectionDraw {
        var seed: UInt64 = 0x7A9B_4F11_0042
        mutating func next(_ count: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 32) % count
        }
    }

    /// Alternate indexed and unindexed publications, occasionally skipping
    /// a bridge snapshot. A fresh index is the reference for every sort.
    private static func testIndexedProjection() {
        for state in ["downloading", "seeding", "queued", "paused", "checking", "error", "new state"] {
            precondition(stateLabel(state) == state.capitalized)
        }
        defer { LibraryRowTransition.clear() }
        var draw = CollectionDraw()
        let idle = SmartCollection(name: "Idle", availability: .below, copies: 4, lastTransfer: .inactive,
                                   duration: 1, unit: .minutes)
        let states = ["seeding", "paused", "downloading", "checking", "waiting"]
        func sample(_ id: Int) -> Torrent {
            var item = Torrent(id: id, name: "Archive \(draw.next(27))", infoHash: String(id),
                               state: states[draw.next(states.count)])
            item.downloadRate = Double(draw.next(4))
            item.uploadRate = Double(draw.next(8))
            item.totalSize = Double(draw.next(10))
            item.progress = Double(draw.next(8)) / 8.0
            item.peerCount = draw.next(5)
            item.eta = draw.next(4) == 0 ? "" : "1m"
            item.wantedRemaining = Double(draw.next(1000))
            item.ratio = Double(draw.next(6)) / 2.0
            item.pendingAction = draw.next(7) == 0 ? "pausing" : ""
            item.queuePosition = draw.next(17)
            item.tags = id.isMultiple(of: 3) ? "Manual" : ""
            item.lastActivityAt = 900 + Double(draw.next(65))
            item.observedCopies = draw.next(5)
            return item
        }
        var steps = 0
        for order in LibraryOrder.allCases {
            for reversed in [false, true] {
                var input = (1...72).map(sample)
                var index = LibraryIndex()
                var now = 1_000.0
                func project(_ index: inout LibraryIndex) -> [LibraryIndex.Row] {
                    index.rows(input, order: order, query: "Archive", filter: .all,
                               reversed: reversed, collection: idle, now: now)
                }
                _ = project(&index)
                for step in 0..<32 {
                    let before = input
                    let size = step == 30 ? 65 : [1, 1, 2, 5][step % 4]
                    var positions = Set<Int>()
                    while positions.count < size { positions.insert(draw.next(input.count)) }
                    for offset in positions { input[offset] = sample(input[offset].id) }
                    if step == 9 { now += 1 }
                    if step == 19 { now -= 8 }
                    if step == 23 { input[positions.min()!].tags = "Changed" }
                    if step == 27 {
                        // A skipped frame cannot borrow offsets from another transition.
                        let skipped = input
                        input[0].state = "error"
                        LibraryRowTransition.record(from: skipped, to: input, indices: [0])
                        precondition(LibraryRowTransition.changedOffsets(from: before, to: input) == nil)
                    } else if step == 31 {
                        LibraryRowTransition.clear()
                        input.swapAt(0, 7)
                    } else {
                        LibraryRowTransition.record(from: before, to: input, indices: positions.sorted())
                        precondition(LibraryRowTransition.changedOffsets(from: before, to: input) == positions.sorted())
                    }
                    let actual = project(&index)
                    let target = LibraryTargets([before[0], before[4]])
                    if target.sameAvailability(from: before, to: input) {
                        precondition(target.resolve(in: before)?.allSatisfy(\.canRevise) ==
                                     target.resolve(in: input)?.allSatisfy(\.canRevise))
                    }
                    var fresh = LibraryIndex()
                    let expected = project(&fresh)
                    precondition(actual.map(\.id) == expected.map(\.id), "Index drift on \(order), step \(step)")
                    precondition(actual.map(\.groups) == expected.map(\.groups))
                    for position in actual.indices {
                        precondition(index.visiblePosition(actual[position].id, in: actual) == position)
                    }
                    precondition(index.torrentIDs == fresh.torrentIDs && index.matchingIDs == fresh.matchingIDs)
                    precondition(index.stateCounts == fresh.stateCounts && index.groupCounts == fresh.groupCounts)
                    precondition(index.canPause == fresh.canPause && index.canResume == fresh.canResume)
                    precondition(index.nextCollectionChange == fresh.nextCollectionChange)
                    precondition(index.torrent(input[0].id, in: input) == input[0])
                    precondition(index.entries([1, 8], in: input).map(\.id) == (step == 31 ? [8, 1] : [1, 8]))
                    precondition(index.entries([1, 8], in: before).map(\.id) == [1, 8])
                    steps += 1
                }
            }
        }
        print("PASS: \(steps) indexed updates, skipped frames and fallback reads match fresh projections in all sort orders")
    }

    /// Keep a simple reference implementation separate from the cached
    /// membership checks. Include backwards time jumps, unchanged arrays,
    /// same-size replacements and membership changes with equal totals.
    private static func testCollectionIndexTransitions() {
        var random = CollectionDraw()
        var clock: Double = 5_000
        var rows: [Torrent] = []
        var nextID = 0
        var index = LibraryIndex()
        let rules: [SmartCollection?] = [
            nil,
            SmartCollection(name: "Quiet", status: .seeding, traffic: .quiet, availability: .below,
                            copies: 3, folder: "/Archive", ratio: .atLeast, threshold: 1.5,
                            lastTransfer: .inactive, duration: 1, unit: .minutes),
            SmartCollection(name: "Watch", matchAny: true, traffic: .sending, availability: .unknown,
                            ratio: .below, threshold: 0.5, lastTransfer: .never),
            SmartCollection(name: "Recent", lastTransfer: .within, duration: 2, unit: .minutes),
            SmartCollection(name: "Busy", traffic: .active, availability: .atLeast, copies: 1),
            SmartCollection(name: "Rare", availability: .exactly, copies: 0)
        ]
        let folders = ["/Archive", "/Archive/Images", "/Archive2", "/Unrelated"]
        let states = ["seeding", "paused", "downloading", "waiting"]
        var status = LibraryFilter.all
        var collection = 0
        var query = ""
        var group = LibraryGroup.all
        var reversed = false

        func sample(_ id: Int) -> Torrent {
            Torrent(id: id, name: (id.isMultiple(of: 2) ? "Even " : "Odd ") + String(id),
                    state: states[id % states.count], ratio: 1.5, downloadDir: folders[id % folders.count],
                    queuePosition: id % 4, tags: id.isMultiple(of: 3) ? "Manual" : "",
                    lastActivityAt: clock - 60, observedCopies: id % 3)
        }
        func included(_ row: Torrent) -> Bool {
            if status != .all && row.state != status.state { return false }
            if group == .untagged && !row.tags.isEmpty || group == .tag("Manual") && row.tags.isEmpty { return false }
            if !query.isEmpty && !row.name.hasPrefix(query) { return false }
            switch collection {
            case 1:
                return row.state == "seeding" && row.downloadRate == 0 && row.uploadRate == 0 &&
                    (0...2).contains(row.observedCopies) && row.ratio >= 1.5 &&
                    (row.downloadDir == folders[0] || row.downloadDir == folders[1]) &&
                    row.lastActivityAt > 0 && clock - row.lastActivityAt >= 60
            case 2:
                return row.uploadRate > 0 || row.observedCopies == -1 || row.ratio < 0.5 || row.lastActivityAt == 0
            case 3: return row.lastActivityAt > 0 && clock - row.lastActivityAt < 120
            case 4: return row.observedCopies >= 1 && row.uploadRate + row.downloadRate > 0
            case 5: return row.observedCopies == 0
            default: return true
            }
        }

        for step in 0..<12_000 {
            let item = random.next(max(rows.count, 1))
            switch rows.isEmpty ? 0 : random.next(23) {
            case 0, 1:
                if rows.count < 22 { rows.append(sample(nextID)); nextID += 1 }
            case 2: rows.remove(at: item)
            case 3: rows[item] = sample(nextID); nextID += 1
            case 4: rows.swapAt(item, random.next(rows.count))
            case 5: rows[item].state = states[random.next(states.count)]
            case 6: rows[item].ratio = Double(random.next(5)) / 2
            case 7: rows[item].observedCopies = random.next(6) - 1
            case 8: rows[item].downloadDir = folders[random.next(folders.count)]
            case 9: rows[item].lastActivityAt = random.next(3) == 0 ? 0 : clock - Double(random.next(180))
            case 10: rows[item].uploadRate = Double(random.next(4))
            case 11: rows[item].downloadRate = Double(random.next(3))
            case 12: rows[item].tags = rows[item].tags.isEmpty ? "Manual" : ""
            case 13: rows[item].queuePosition = random.next(6)
            case 14: status = [LibraryFilter.all, .seeding, .all, .paused][random.next(4)]
            case 15: group = [LibraryGroup.all, .untagged, .all, .tag("Manual")][random.next(4)]
            case 16: query = ["", "Odd", "Even", ""][random.next(4)]
            case 17: reversed.toggle()
            case 18, 19: collection = random.next(rules.count)
            case 20: rows[item].pendingAction = rows[item].pendingAction.isEmpty ? "pausing" : ""
            default: clock += Double(random.next(190) - 40)
            }
            func evaluate() -> [LibraryIndex.Row] {
                index.rows(rows, order: .queue, query: query, filter: status, group: group, reversed: reversed,
                           collection: rules[collection], now: clock)
            }
            let actual = evaluate()
            let expected = rows.filter(included).sorted { lhs, rhs in
                let a = (lhs.queuePosition, lhs.id), b = (rhs.queuePosition, rhs.id)
                return reversed ? b < a : a < b
            }
            precondition(actual.map(\.id) == expected.map(\.id), "Wrong collection at step \(step)")
            precondition(actual.allSatisfy { rows[$0.offset].id == $0.id })
            precondition(index.torrentIDs == Set(rows.map(\.id)))
            precondition(index.canPause == rows.contains(where: \.canPause))
            precondition(index.canResume == rows.contains(where: { $0.state == "paused" && $0.pendingAction.isEmpty }))
            precondition(LibraryIndex.sharesStorage(actual, evaluate()))
        }
        print("PASS: 12000 deterministic library mutations match the uncached filter and sort oracle")
    }

    @MainActor private static func testPaletteTransitions() {
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let flow = TorrentLocationFlow()
        let source = Torrent(id: 5, name: "Primary", infoHash: "first", state: "downloading", addedDate: "day one")
        let other = Torrent(id: 7, name: "Other", infoHash: "second", state: "paused")
        func context() -> LibraryCommandContext {
            TransferSnapshot(store: store, controls: controls, location: flow).context
        }
        var previous: CommandPaletteCatalog?
        for round in 0..<192 {
            let scenario = round % 16
            store.state = GUIState()
            store.state.torrents = [source, other]
            store.state.selectedTorrentId = source.id
            controls.clearFilters()
            controls.editor = nil
            controls.collectionEditor = nil
            controls.showSearch = false
            let snapshot = context()
            snapshot.openCommandPalette()
            let session = controls.commandPalette!
            let action = session.entries.first { $0.title == "Pause" }!
            if let previous {
                controls.dismissPalette(previous.id)
                controls.dismissPalette(session.id, choosing: previous.entries.first)
                precondition(controls.finishPalette(previous.id) == nil)
                precondition(controls.commandPalette?.id == session.id)
            }
            snapshot.openCommandPalette()
            precondition(controls.commandPalette?.id == session.id)
            controls.dismissPalette(session.id, choosing: scenario == 0 ? nil : action)
            controls.dismissPalette(session.id, choosing: session.entries.first)
            snapshot.openCommandPalette()
            precondition(controls.showCommandPalette && controls.commandPalette == nil && !snapshot.canPresent)
            switch scenario {
            case 1: store.state.showAddTorrent = true
            case 2: store.state.showRemoveConfirm = true
            case 3: store.state.showSettings = true
            case 4: controls.editor = .rules
            case 5: controls.collectionEditor = SmartCollection()
            case 6: controls.showSearch = true
            case 7: store.state.selectedTorrentId = other.id
            case 8: store.state.torrents.removeFirst()
            case 9: store.state.torrents[0].infoHash = "replacement"
            case 10: store.state.torrents[0].addedDate = "day two"
            case 11: store.state.torrents[0].pendingAction = "pausing"
            case 12: store.state.torrents[0].state = "paused"
            case 13: controls.filter = .paused
            case 14: store.state.torrents[0].downloadRate = 256
            case 15: store.state.torrents.reverse()
            default: break
            }
            let command = controls.finishPalette(session.id)
            precondition((command == nil) == (scenario == 0))
            precondition(!controls.showCommandPalette && controls.finishPalette(session.id) == nil)
            let accepted = command?.perform(in: snapshot) == true
            precondition(accepted == (scenario >= 14), "Incorrect palette action at round \(round)")
            precondition(store.state.libraryOperation == (accepted ? "pause" : ""))
            precondition(store.state.libraryIds == (accepted ? "5" : ""))
            previous = session
        }
        print("PASS: 192 palette sessions reject late callbacks, duplicate choices and changed command targets")
    }
}

extension TorrentLibraryTests {
    @MainActor private static func testLargeMenuBatch() {
        defer { LibraryRowTransition.clear() }
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let location = TorrentLocationFlow()
        store.state.torrents = (0..<96).map {
            Torrent(id: $0, name: "Batch \($0)", infoHash: String($0), state: "paused", queuePosition: $0)
        }
        func context() -> LibraryCommandContext {
            TransferSnapshot(store: store, controls: controls, location: location).context
        }
        context().selectAll()
        let initial = context()
        precondition(initial.ids.count == 96 && initial.canResume && !initial.canPause)
        for step in 0..<72 {
            let before = store.state.torrents
            let offset = 95 - step
            let previous = context()
            switch step % 9 {
            case 0: store.state.torrents[offset].downloadRate += 17
            case 1: store.state.torrents[offset].state = "downloading"
            case 2: store.state.torrents[offset].pendingAction = "removing"
            case 3: store.state.torrents[offset].timers.limitUntil = 900
            case 4: store.state.torrents[offset].queuePriority = "first"
            case 5: store.state.torrents[offset].tags = "Testing"
            case 6: store.state.torrents[offset].infoHash = "replacement"
            case 7: store.state.torrents[offset].name += " modified"
            default: store.state.torrents[offset].addedDate = "new admission"
            }
            if step.isMultiple(of: 7) { LibraryRowTransition.clear() }
            else { LibraryRowTransition.record(from: before, to: store.state.torrents, indices: [offset]) }
            let live = context()
            precondition(controls.index.menuBatch != nil && live.ids == initial.ids)
            precondition((live == previous) == step.isMultiple(of: 9))
            precondition(live.canResume && live.canPause == (step > 0) && !live.canRemove)
            controls.index.menuBatch = nil
            precondition(live == context(), "An indexed batch must agree with an uncached menu")
        }
        precondition(initial.selectedCommands.entries.isEmpty, "A reused ID invalidates a retained selection")
        controls.restorePrimary(0, tab: .overview, store: store)
        precondition(context().ids == [0] && controls.index.menuBatch == nil)
        print("PASS: 72 large-selection menu changes preserve identities and agree with freshly resolved actions")
    }

    @MainActor private static func testCollapsedSidebar() {
        defer { LibraryRowTransition.clear() }
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let flow = TorrentLocationFlow()
        controls.sort(by: .download)
        store.state.torrents = [
            Torrent(id: 1, name: "One", state: "downloading", downloadRate: 1, totalSize: 1024, pieceCount: 2),
            Torrent(id: 2, name: "Two", state: "downloading", downloadRate: 10, totalSize: 1024, pieceCount: 2)
        ]
        store.state.selectedTorrentId = 2
        func sidebar() -> TransferTable {
            let current = TransferSnapshot(store: store, controls: controls, location: flow)
            return TransferTable(library: current.context, torrents: store.state.torrents, isDark: false,
                                 sidebar: true)
        }
        let coordinator = sidebar().makeCoordinator()
        let scroll = coordinator.create()
        let table = scroll.documentView as! TransferTable.Table
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.contentView = nil; window.close() }
        scroll.layoutSubtreeIfNeeded()
        precondition(table.numberOfRows == 2 && table.selectedRow == 0)
        store.send(.toggleSidebar)
        coordinator.update(sidebar(), table: table)
        store.state.torrents.append(Torrent(id: 3, name: "Three", state: "paused"))
        store.state.selectedTorrentId = 1
        controls.compactRows = true
        for i in 0..<48 {
            let old = store.state.torrents
            store.state.torrents[0].downloadRate = i.isMultiple(of: 2) ? 128_000 : 3
            LibraryRowTransition.record(from: old, to: store.state.torrents, indices: [0])
            coordinator.update(sidebar(), table: table)
            precondition(table.numberOfRows == 2 && table.selectedRow == 0)
        }
        precondition(coordinator.contextMenu(IndexSet(integer: 0)) == nil)
        store.send(.toggleSidebar)
        coordinator.update(sidebar(), table: table)
        scroll.layoutSubtreeIfNeeded()
        precondition(table.numberOfRows == 3 && table.selectedRow == 1 && table.rowHeight == 40)
        for i in 0..<48 {
            let old = store.state.torrents
            let rate = i.isMultiple(of: 2) ? 128_000.0 : 3
            store.state.torrents[0].downloadRate = rate
            LibraryRowTransition.record(from: old, to: store.state.torrents, indices: [0])
            coordinator.update(sidebar(), table: table)
            scroll.layoutSubtreeIfNeeded()
            let expected = i.isMultiple(of: 2) ? 0 : 1
            precondition(table.selectedRow == expected && store.state.selectedTorrentId == 1)
            let row = table.view(atColumn: 0, row: expected, makeIfNecessary: true) as! TransferTable.SidebarCell
            precondition(row.accessibilityLabel()?.contains(formatRate(rate)) == true)
        }
        print("PASS: collapsed sidebar defers 48 updates and catches up before 48 live speed-sort moves")
    }

    @MainActor private static func testNativeCollectionTransitions() {
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let flow = TorrentLocationFlow()
        let original = [
            Torrent(id: 1, name: "One", infoHash: "a", state: "downloading", queuePosition: 0),
            Torrent(id: 2, name: "Two", infoHash: "b", state: "paused", queuePosition: 1),
            Torrent(id: 3, name: "Three", infoHash: "c", state: "seeding", queuePosition: 2)
        ]
        let active = SmartCollection(name: "Transferring", traffic: .active)
        controls.setSmartCollections([active])
        func snapshot() -> TransferSnapshot {
            TransferSnapshot(store: store, controls: controls, location: flow)
        }
        func list() -> TransferTable {
            TransferTable(library: snapshot().context, torrents: store.state.torrents, isDark: false)
        }
        func reset() {
            store.state.torrents = original
            store.state.selectedTorrentId = 1
            store.state.libraryIds = ""
            store.state.libraryOperation = ""
            controls.showSearch = false
            controls.clearFilters()
            controls.restorePrimary(1, tab: .overview, store: store)
        }
        reset()
        let coordinator = list().makeCoordinator()
        let scroll = coordinator.create()
        let table = scroll.documentView as! TransferTable.Table
        let tracking = LibraryMenuSource()
        let center = NotificationCenter.default
        let parent = NSMenu(title: "View")
        let nested = NSMenu(title: "Smart Collections")
        parent.addItem(withTitle: "Smart Collections", action: nil, keyEquivalent: "").submenu = nested
        func begin(_ menu: NSMenu) { center.post(name: NSMenu.didBeginTrackingNotification, object: menu) }
        func end(_ menu: NSMenu) { center.post(name: NSMenu.didEndTrackingNotification, object: menu) }
        func drain() {
            var arrived = false
            DispatchQueue.main.async { arrived = true }
            let until = Date.now.addingTimeInterval(2)
            while !arrived && Date.now < until { _ = RunLoop.main.run(mode: .default, before: until) }
            precondition(arrived)
        }
        for round in 0..<64 {
            reset()
            let rendered = list()
            coordinator.update(rendered, table: table)
            let current = rendered.library
            tracking.update(current)
            begin(parent)
            begin(nested)
            controls.showCollection(active.id)
            let hidden = snapshot().selection
            precondition(hidden.hidden)
            tracking.update(snapshot().context)
            controls.query = "Two"
            controls.clearFilters()
            controls.presentation = .detail
            controls.reconcile(hidden, store: store)
            precondition(controls.presentation == .detail, "A stale selection cannot close the detail layout")
            controls.presentation = .split
            precondition(store.state.selectedTorrentId == 1, "Late filter callback displaced the current owner")
            let drag = TransferTable.QueueDrag(IndexSet(integer: 2), in: rendered)!
            let targets = IndexSet([0, 2])
            let menu = coordinator.contextMenu(targets)!
            let pause = menu.indexOfItem(withTitle: "Pause Selected")
            precondition(pause >= 0)
            let scenario = round % 8
            switch scenario {
            case 0: store.state.torrents.removeLast()
            case 1: store.state.torrents[2].infoHash = "changed"
            case 2: store.state.torrents[2].addedDate = "new admission"
            case 3: controls.showSearch = true
            case 4: controls.query = "One"
            case 5: store.state.torrents[2].pendingAction = "removing"
            case 6: store.state.torrents[2].queuePosition = -1
            default: store.state.torrents[2].uploadRate = 10
            }
            let moved = drag.action(to: 0, in: current)
            precondition((moved != nil) == (scenario == 7), "Invalid drag at round \(round)")
            if scenario <= 4 {
                precondition(coordinator.contextMenu(targets) == nil)
                table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
                precondition(store.state.selectedTorrentId == 1 && controls.selected == [1])
                precondition(table.selectedRow == 0, "A stale native highlight remained visible")
            }
            menu.performActionForItem(at: pause)
            if scenario <= 3 {
                precondition(store.state.libraryOperation.isEmpty, "A stale action changed a partial or replaced batch")
            } else {
                precondition(store.state.libraryOperation == "pause")
                precondition(store.state.libraryIds == (scenario == 5 ? "1" : "1,3"))
            }
            tracking.update(snapshot().context)
            end(parent)
            precondition(tracking.value == current)
            store.state.undoTitle = "Queue move"
            store.state.undoRevision = 1 + round
            let last = snapshot().context
            tracking.update(last)
            end(nested)
            precondition(tracking.value == current)
            drain()
            precondition(tracking.value == last, "Newest snapshot was lost after menu tracking")
        }
        reset()
        controls.select([1, 2, 3], rows: snapshot().context.rows, store: store)
        let removedPrimary = store.state.selectedTorrentId
        store.state.torrents.removeAll { $0.id == removedPrimary }
        let surviving = snapshot().selection
        precondition(surviving.hidden && surviving.visible.count == 2)
        controls.reconcile(surviving, store: store)
        precondition(controls.selected == surviving.visible && store.state.selectedTorrentId == surviving.replacement)
        store.state.torrents = []
        let empty = snapshot().selection
        precondition(empty.hidden && empty.visible.isEmpty && empty.replacement == -1)
        controls.reconcile(empty, store: store)
        precondition(controls.selected.isEmpty && store.state.selectedTorrentId == -1)
        reset()
        store.state.torrents.removeFirst()
        let deleted = snapshot().selection
        precondition(deleted.hidden && deleted.visible.isEmpty, "An unfiltered list cannot retain a deleted owner")
        controls.reconcile(deleted, store: store)
        precondition(store.state.selectedTorrentId == -1)
        print("PASS: 64 native nested menu cycles guard filtered selections, reused IDs, batch actions and drag destinations")
    }

    @MainActor private static func testReviewedTransfers() {
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let flow = TorrentLocationFlow()
        let first = Torrent(id: 10, name: "First", infoHash: "a", state: "downloading", addedDate: "one")
        let second = Torrent(id: 20, name: "Second", infoHash: "b", state: "paused", addedDate: "two")
        func reset() {
            store.state = GUIState()
            store.state.torrents = [first, second]
            store.state.selectedTorrentId = 10
        }
        reset()
        let initial = TransferSnapshot(store: store, controls: controls, location: flow).context
        let review = TransferVisit(store: store, controls: controls)
        let paused = SmartCollection(name: "Paused", status: .paused)
        var renamed = paused
        renamed.name = "On hold"
        precondition(controls.editCollection(nil, to: paused))
        precondition(controls.editCollection(paused, to: renamed))
        precondition(controls.beginCollectionEditor(paused.id) && controls.collectionEditor == renamed)
        precondition(!controls.beginCollectionEditor() && controls.collectionEditor == renamed)
        controls.collectionEditor = nil
        precondition(!controls.editCollection(paused, to: nil))
        precondition(controls.editCollection(renamed, to: nil))
        precondition(!controls.beginCollectionEditor(renamed.id) && controls.collectionEditor == nil)
        precondition(!controls.editCollection(renamed, to: paused) && controls.smartCollections.isEmpty)
        let panel = TransferLimitsPanel.editor([first, second], store: store, controls: controls, parent: nil)
        controls.editTags([first, second])
        store.state.torrents[0].addedDate = "replaced"
        precondition(review.resolved(in: store.state.torrents, controls: controls) == nil)
        precondition(!controls.applyTag("Batch", to: [10, 20], store: store))
        controls.editor = nil
        precondition(!panel.apply("{\"uploadLimit\":45}"))
        let replacement = TransferLimitsPanel.editor(store.state.torrents, store: store, controls: controls, parent: nil)
        precondition(replacement !== panel && !panel.apply("{\"uploadLimit\":45}"))
        store.state.torrents[1].pendingAction = "removing"
        precondition(!replacement.apply("{\"uploadLimit\":45}"))
        replacement.panel.close()
        precondition(controls.limitPanels.isEmpty && replacement.panel.contentViewController == nil &&
                     store.state.libraryOperation.isEmpty)
        initial.remove()
        precondition(!store.state.showRemoveConfirm)
        initial.show(.peers)
        precondition(store.state.detailTab == 0, "A stale menu must not switch a replacement transfer's tab")
        for scenario in 0..<6 {
            reset()
            store.send(.showRemoveConfirm(torrentId: first.id))
            let pending = TransferRemovalReview(store.state)!
            store.state.selectedTorrentId = second.id
            store.state.actionTorrentId = second.id
            switch scenario {
            case 0: store.state.torrents.removeFirst()
            case 1: store.state.torrents[0].pendingAction = "moving"
            case 2: store.state.torrents[0].infoHash = "replaced"
            case 3: store.send(.showRemoveConfirm(torrentId: second.id))
            case 4: store.state.showAddTorrent = true
            default: store.state.torrents.reverse()
            }
            pending.finish(store, confirmed: true)
            precondition(store.state.actionTorrentId == (scenario == 5 ? first.id : second.id))
            precondition(store.state.showRemoveConfirm == (scenario == 3))
            if scenario == 3 { precondition(store.state.removalTargetId == second.id) }
            precondition(!store.state.removeDeleteFiles)
            store.state.actionTorrentId = -1
            pending.finish(store, confirmed: true)
            precondition(store.state.actionTorrentId == -1, "Removal confirmation must be consumed once")
        }
        print("PASS: stale editors, limit panels, history and removal confirmations never target replacement transfers")
    }

    @MainActor private static func testRemovalSheetInterruption() {
        let store = GUIStore()
        store.state.torrents = [Torrent(id: 8, name: "Missing", state: "error")]
        let presentation = TransferRemovalPresentation()
        store.send(.showRemoveConfirm(torrentId: 8))
        store.state.actionTorrentId = -1
        presentation.present(store, on: nil)
        precondition(!store.state.showRemoveConfirm && store.state.actionTorrentId == -1)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.animationBehavior = .none
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        for response in [NSApplication.ModalResponse.abort, .alertFirstButtonReturn, .alertSecondButtonReturn] {
            store.send(.showRemoveConfirm(torrentId: 8))
            store.state.actionTorrentId = -1
            presentation.present(store, on: window)
            let sheet = window.attachedSheet!
            sheet.alphaValue = 0
            sheet.ignoresMouseEvents = true
            sheet.animationBehavior = .none
            window.endSheet(sheet, returnCode: response)
            let deadline = Date().addingTimeInterval(5)
            while presentation.review != nil && Date() < deadline {
                _ = RunLoop.main.run(mode: .default, before: deadline)
            }
            precondition(!store.state.showRemoveConfirm && presentation.review == nil)
            precondition(store.state.actionTorrentId == (response == .alertSecondButtonReturn ? 8 : -1))
        }
        print("PASS: missing hosts, system sheet aborts and cancellation release the library without removing files")
    }

    @MainActor private static func testAddSheetTransitions() {
        let store = GUIStore()
        let presentation = TorrentAddPresentation()
        let observed = store.$state.map(\.showAddTorrent).removeDuplicates().sink { visible in
            presentation.update(store, visible: visible)
        }
        defer { observed.cancel() }
        var updates = 0
        let events = store.objectWillChange.sink { _ in updates += 1 }
        defer { events.cancel() }
        let inactive = presentation.binding(for: store, adding: false)
        inactive.wrappedValue = true
        precondition(updates == 0 && !store.state.showAddTorrent)
        var previous = inactive
        for i in 0..<32 {
            store.send(.showAddTorrent)
            let current = presentation.binding(for: store, adding: true)
            store.state.addTorrentPath = "/test/\(i).torrent"
            let before = updates
            previous.wrappedValue = false
            current.wrappedValue = true
            precondition(!previous.wrappedValue && current.wrappedValue && updates == before)
            if i.isMultiple(of: 2) { store.send(.hideAddTorrent) } else { current.wrappedValue = false }
            current.wrappedValue = false
            precondition(!store.state.showAddTorrent && !current.wrappedValue && updates == before + 1)
            previous = current
        }
        let other = GUIStore()
        store.send(.showAddTorrent)
        let retained = presentation.binding(for: store, adding: true)
        other.send(.showAddTorrent)
        presentation.update(other, visible: true)
        retained.wrappedValue = false
        precondition(store.state.showAddTorrent && other.state.showAddTorrent)
        let open = presentation.binding(for: other, adding: true)
        SwellStoreLifetime.close(other)
        open.wrappedValue = false
        precondition(!open.wrappedValue && other.state.showAddTorrent)
        print("PASS: 32 Add reviews close once and ignore delayed dismissals from earlier sheets or stores")
    }

    @MainActor private static func testClosedLibraryCommands() {
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let first = Torrent(id: 1, name: "One", state: "downloading")
        let second = Torrent(id: 2, name: "Two", state: "paused")
        store.state.torrents = [first, second]
        controls.restorePrimary(first.id, tab: .files, store: store)
        let snapshot = TransferSnapshot(store: store, controls: controls, location: TorrentLocationFlow())
        let command = CommandPaletteCatalog(snapshot.context).entries.first { $0.title == "Pause" }!
        let panel = TransferLimitsPanel.editor([first], store: store, controls: controls, parent: nil)
        store.send(.showRemoveConfirm(torrentId: first.id))
        let review = TransferRemovalReview(store.state)!
        SwellStoreLifetime.close(store)
        precondition(controls.limitPanels.isEmpty && !panel.apply("{\"uploadLimit\":45}"))
        review.finish(store, confirmed: true)
        precondition(store.state.showRemoveConfirm)
        store.state.showRemoveConfirm = false
        controls.editTags([first])
        precondition(!controls.applyTag("New", to: [first.id], store: store))
        controls.editor = nil
        controls.revealTransfer(second.id, store: store)
        controls.select([second.id], rows: snapshot.context.rows, store: store)
        snapshot.context.show(.pieces)
        snapshot.context.togglePause()
        snapshot.context.openCommandPalette()
        precondition(!command.perform(in: snapshot.context))
        precondition(!controls.showCommandPalette && !snapshot.context.canPresent)
        precondition(store.state.selectedTorrentId == first.id && store.state.detailTab == TransferTab.files.rawValue)
        precondition(store.state.libraryOperation.isEmpty && controls.selected == [first.id])
        print("PASS: closed libraries release limit panels and reject delayed menu, sheet, selection and palette callbacks")
    }

    @MainActor private static func testNavigationTransitions() {
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let location = TorrentLocationFlow()
        let base = [
            Torrent(id: 1, name: "Alpha", infoHash: "a", state: "downloading"),
            Torrent(id: 2, name: "Beta", infoHash: "b", state: "paused", tags: "Manual", observedCopies: 1),
            Torrent(id: 3, name: "Gamma", infoHash: "c", state: "seeding")
        ]
        let rare = SmartCollection(name: "Rare", availability: .below, copies: 2)
        func visit(_ id: Int, _ tab: TransferTab) {
            store.state.selectedTorrentId = id
            store.state.detailTab = tab.rawValue
            controls.restorePrimary(id, tab: tab, store: store)
            controls.recordVisit(TransferVisit(store: store, controls: controls), store: store)
        }
        func context() -> LibraryCommandContext {
            TransferSnapshot(store: store, controls: controls, location: location).context
        }
        for scenario in 0..<64 {
            store.state.torrents = base
            controls.history = TransferHistory()
            controls.clearFilters()
            controls.setSmartCollections([rare])
            visit(1, .files)
            controls.showCollection(rare.id)
            controls.filter = .paused
            controls.group = .tag("Manual")
            controls.query = "Beta"
            visit(2, .trackers)
            let delayed = TransferVisit(store: store, controls: controls)
            controls.clearFilters()
            visit(3, .pieces)
            let pinned = context()
            if scenario & 1 != 0 { store.state.torrents[1].state = "seeding" }
            if scenario & 2 != 0 { store.state.torrents[1].tags = "" }
            if scenario & 4 != 0 { store.state.torrents[1].name = "Changed" }
            if scenario & 8 != 0 { store.state.torrents[1].observedCopies = -1 }
            if scenario & 16 != 0 { controls.setSmartCollections([]) }
            let missing = scenario & 32 != 0
            if missing {
                if scenario.isMultiple(of: 2) { store.state.torrents.remove(at: 1) }
                else { store.state.torrents[1].infoHash = "different transfer" }
            }
            controls.showSearch = true
            pinned.navigate(.back)
            precondition(store.state.selectedTorrentId == 3)
            controls.showSearch = false
            pinned.navigate(.back)
            let wanted = missing ? 1 : 2
            precondition(store.state.selectedTorrentId == wanted && context().ids == [wanted])
            precondition(context().activeTab == (missing ? .files : .trackers))
            precondition(controls.filter == (!missing && scenario & 1 == 0 ? .paused : .all))
            precondition(controls.group == (!missing && scenario & 2 == 0 ? .tag("Manual") : .all))
            precondition(controls.query == (!missing && scenario & 4 == 0 ? "Beta" : ""))
            precondition(controls.collectionID == (!missing && scenario & 24 == 0 ? rare.id : nil))
            controls.recordVisit(delayed, store: store)
            precondition(controls.directions.contains(.forward))
            pinned.navigate(.forward)
            precondition(store.state.selectedTorrentId == 3 && context().activeTab == .pieces)
            precondition(!context().isFiltered && !controls.directions.contains(.forward))
        }
        print("PASS: 64 combinations of deleted owners, renamed rows and changed filters preserve Back and Forward")
    }
}
