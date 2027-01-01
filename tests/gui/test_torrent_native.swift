import AppIntents
import AppKit
import Combine
import SwiftUI
import UserNotifications

extension TorrentLibraryTests {
    @MainActor static func testNativeActions() throws {
        _ = NSApplication.shared
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = home.appendingPathComponent("Library", isDirectory: true)
        let folder = root.appendingPathComponent("Docs", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let payload = folder.appendingPathComponent("part.txt")
        let bytes = Data(repeating: 65, count: 131_072)
        try bytes.write(to: payload)

        var row = Torrent(id: 7, name: "Library", infoHash: String(repeating: "a", count: 40),
                          state: "downloading", progress: 0.25, totalSize: 1_048_576,
                          addedDate: "2026-01-01 10:00", pieceCount: 64, downloadDir: home.path)
        row.metainfoPath = home.appendingPathComponent("source.torrent").path
        let file = TorrentFile(index: 0, path: "Docs/part.txt", size: Double(bytes.count),
                               progress: 1, priority: "normal")
        var state = GUIState()
        state.torrents = [row]
        state.selectedTorrentId = row.id
        state.detailTab = TransferTab.files.rawValue
        state.files = [file]

        let source = SwellQuickLookFile(row, file)!
        let verifiedURL = try source.completeURL()
        precondition(verifiedURL == payload.resolvingSymlinksInPath() && source.current(in: state))
        state.torrents[0].downloadDir = folder.path
        precondition(!source.current(in: state))
        state.torrents = [row]
        state.detailTab = TransferTab.peers.rawValue
        precondition(!source.current(in: state))
        state.detailTab = TransferTab.files.rawValue
        var changed = row
        changed.state = "checking"
        precondition(SwellQuickLookFile(changed, file) == nil)
        changed.state = "paused"
        precondition(SwellQuickLookFile(changed, file) != nil)
        changed.driveId = "wrong-volume"
        precondition((try? SwellQuickLookFile(changed, file)?.completeURL()) == nil)
        var wrong = file
        wrong.size += 1
        precondition((try? SwellQuickLookFile(row, wrong)?.completeURL()) == nil)
        for path in ["../other", "Docs/../other", "/absolute", "Docs//file", "./part.txt", "a\\b"] {
            wrong.path = path
            precondition(SwellQuickLookFile(row, wrong) == nil)
        }
        let outside = home.appendingPathComponent("outside.txt")
        try bytes.write(to: outside)
        try fm.removeItem(at: payload)
        try fm.createSymbolicLink(at: payload, withDestinationURL: outside)
        precondition((try? source.completeURL()) == nil)
        try fm.removeItem(at: payload)
        try bytes.write(to: payload)
        var original = row
        original.seedSource = "file"
        original.name = "outside.txt"
        var originalFile = file
        originalFile.path = original.name
        let originalURL = try SwellQuickLookFile(original, originalFile)!.completeURL()
        precondition(originalURL == outside.resolvingSymlinksInPath())
        print("PASS: Quick Look validates complete content, seed paths, size, drive, tab and symlinks")

        var partial = file
        partial.progress = 0.5
        let target = SwellQuickLookFile(row, partial)!
        precondition((try? target.completeURL()) == nil)
        var sample = SwellQuickLookSample(target)!
        precondition(sample.nextLength == 4096 && (try? sample.write(to: home)) == nil)
        precondition((try? sample.append(Data([0]))) == nil)
        try sample.append(bytes.prefix(sample.nextLength))
        precondition(sample.nextLength == 65_536)
        let excerpt = try sample.write(to: home)
        let content = try Data(contentsOf: excerpt)
        precondition(content == bytes.prefix(4096) && excerpt != payload)
        let attrs = try fm.attributesOfItem(atPath: excerpt.deletingLastPathComponent().path)
        precondition((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let excerptAttrs = try fm.attributesOfItem(atPath: excerpt.path)
        precondition((excerptAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        var movie = partial
        movie.path = "clip.mp4"
        movie.size = 50_000_000
        var preview = SwellQuickLookSample(SwellQuickLookFile(row, movie)!)!
        while preview.nextLength > 0 { try preview.append(Data(repeating: 1, count: preview.nextLength)) }
        precondition(preview.bytes.count == 1_048_576)
        movie.path = "external.m3u8"
        precondition(SwellQuickLookFile(row, movie) == nil)
        // A real generated store receives the wire replies. No app, file
        // handler or Quick Look panel is launched by this fixture.
        let previewStore = GUIStore(initial: state)
        previewStore.state.files = [partial]
        var reads = [[String: Any]]()
        let previewer = SwellQuickLook { _, body in
            reads.append(try! JSONSerialization.jsonObject(with: Data(body.utf8)) as! [String: Any])
        }
        func settle(_ condition: () -> Bool) {
            let end = Date(timeIntervalSinceNow: 3)
            while !condition(), Date() < end {
                _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
            }
            precondition(condition())
        }
        previewer.toggle(partial, id: row.id, store: previewStore)
        precondition(reads.count == 1 && reads[0]["verifiedOnly"] as? Bool == true)
        precondition(reads[0]["length"] as? Int == 4096 && reads[0]["offset"] as? Int == 0)
        var firstToken = (reads[0]["token"] as! UInt64).littleEndian
        let packet = Data(bytes: &firstToken, count: 8) + bytes.prefix(4096)
        previewStore.previewResultEvents.send(packet)
        settle { reads.count == 2 }
        precondition(reads[1]["offset"] as? Int == 4096 && reads[1]["length"] as? Int == 65_536)
        let second = reads[1]["token"] as! Int
        previewStore.previewResultEvents.send(packet) // duplicate response to the first token
        previewStore.state.previewResult = "{\"token\":\(second),\"waiting\":true}"
        settle { previewer.url != nil }
        let temporary = previewer.url!
        let snapshot = try Data(contentsOf: temporary)
        precondition(snapshot == bytes.prefix(4096) && !previewer.busy)
        previewer.url = nil // Apple's binding on panel dismissal
        precondition(!fm.fileExists(atPath: temporary.deletingLastPathComponent().path))
        previewer.toggle(partial, id: row.id, store: previewStore)
        previewStore.state.selectedTorrentId = -1
        settle { !previewer.busy }
        precondition(previewer.url == nil && previewer.issue == nil)

        // Reopening the exact same row before the previous deferred
        // invalidation is delivered must leave the new read alive.
        previewStore.state.selectedTorrentId = row.id
        previewer.toggle(partial, id: row.id, store: previewStore)
        previewStore.state.selectedTorrentId = -1
        previewer.cancel()
        previewStore.state.selectedTorrentId = row.id
        previewer.toggle(partial, id: row.id, store: previewStore)
        let count = reads.count
        previewStore.previewResultEvents.send(packet)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        precondition(previewer.busy && reads.count == count)
        var lastToken = (reads.last!["token"] as! UInt64).littleEndian
        previewStore.previewResultEvents.send(Data(bytes: &lastToken, count: 8) + bytes.prefix(4096))
        previewStore.shutdown {}
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        precondition(!previewer.busy && previewer.url == nil && reads.count == count)
        previewer.toggle(partial, id: row.id, store: previewStore)
        precondition(!previewer.busy && reads.count == count)
        print("PASS: verified prefix delivery rejects stale packets, retires changed targets and removes temporary files")
        partial.priority = "skip"
        precondition(SwellQuickLookFile(row, partial) == nil)
        partial.priority = "normal"
        partial.progress = -1
        precondition(SwellQuickLookFile(row, partial) == nil)
        print("PASS: incomplete files use bounded private excerpts and reject missing, skipped or unknown data")

        let search = FileSearchIndex()
        var other = file
        other.index = 3
        other.path = "Clips/trailer.mp4"
        search.query = "trailer"
        var previewed = [Int](), edited = [Int]()
        let files = TorrentFileTable(transferID: row.id, torrent: row, files: search.rows([file, other]),
            multiple: true, search: search, play: { _ in preconditionFailure("Space must open Quick Look") },
            change: { file, _ in edited.append(file.index) }, quickLook: { previewed.append($0.index) })
        let coordinator = files.makeCoordinator()
        let scroll = coordinator.make()
        let table = scroll.documentView as! TorrentFileTable.Table
        table.selectRowIndexes([0], byExtendingSelection: false)
        let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ",
            isARepeat: false, keyCode: 49)!
        table.keyDown(with: space)
        let menu = coordinator.menu(row: 0)!
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Quick Look"))
        precondition(previewed == [3, 3])
        print("PASS: Space and the contextual menu preview the filtered file’s metadata index")
        func staleSnapshot(_ owner: Torrent, _ live: TorrentFile) -> TorrentFileTable {
            TorrentFileTable(transferID: owner.id, torrent: owner, files: [live], multiple: true,
                search: search, play: { _ in preconditionFailure("Stale target") },
                change: { item, _ in edited.append(item.index) }, quickLook: { previewed.append($0.index) })
        }
        var replacement = row
        replacement.addedDate += " changed"
        precondition(PaneRows(id: row.id, torrent: row).fileOwner !=
                     PaneRows(id: replacement.id, torrent: replacement).fileOwner)
        var renamed = other
        renamed.path = "Clips/different.mp4"
        for next in [staleSnapshot(replacement, other), staleSnapshot(row, file), staleSnapshot(row, renamed)] {
            coordinator.update(next, table: table)
            menu.performActionForItem(at: menu.indexOfItem(withTitle: "Quick Look"))
            menu.performActionForItem(at: menu.indexOfItem(withTitle: "High"))
        }
        precondition(previewed == [3, 3] && edited.isEmpty)
        coordinator.update(files, table: table)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "High"))
        precondition(edited == [3])
        print("PASS: old file menus ignore reused IDs, filtered-out files and changed paths")

        let document = URL(fileURLWithPath: row.metainfoPath)
        for path in [document, payload, root] {
            let item = try SwellFinder.transfer(for: path, rows: [row])
            precondition(item.id == row.id)
        }
        precondition((try? SwellFinder.transfer(for: home.appendingPathComponent("Library2"), rows: [row])) == nil)
        let proposed = home.appendingPathComponent("New/Library", isDirectory: true)
        let plan = try SwellFinder.location([proposed], rows: [row])
        precondition(plan.relinkOnly && !plan.canMove && plan.matches([row]))
        if case let .libraryCommand(ids, action, path) = plan.action(moveData: true) {
            precondition(ids == "7" && action == "drive-relink" && path == proposed.deletingLastPathComponent().path)
        } else { preconditionFailure("Finder must never move or delete originals") }
        precondition((try? SwellFinder.location([proposed], rows: [row, row])) == nil)
        precondition((try? SwellFinder.location([proposed, outside], rows: [row, original])) == nil)
        precondition(!SwellFinder.local(URL(string: "file://example.invalid/path")!))
        precondition((try? SwellFinder.magnet("https://example.invalid")) == nil)
        precondition((try? SwellFinder.magnet("magnet:?xt=urn:btih:short")) == nil)
        let link = "magnet:?xt=urn:btih:" + row.infoHash
        let reviewed = try SwellFinder.magnet(" \(link)\n")
        precondition(reviewed.absoluteString == link)
        let delegate = GUILifecycleDelegate()
        precondition(delegate.responds(to: NSSelectorFromString("applicationWillFinishLaunching:")))
        precondition(delegate.responds(to: NSSelectorFromString("applicationDidFinishLaunching:")))
        if !SwellNativeActions.bundled {
            delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
            delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
            precondition(!(NSApp.servicesProvider is SwellNativeActions))
        }
        let service = SwellNativeActions()
        for message in ["swellAdd", "swellLocate", "swellInspect"] {
            precondition(service.responds(to: NSSelectorFromString(message + ":userData:error:")))
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        precondition(board.setString("Unsupported input", forType: .string))
        var error: NSString?
        service.swellAdd(board, userData: nil, error: &error)
        precondition(error != nil)
        precondition(SwellAppShortcuts.appShortcuts.count == 3)
        precondition(SwellShortcutProfile.caseDisplayRepresentations.count == 5)
        print("PASS: Finder services resolve owned content and require reviewed relinks, Shortcuts expose built-in actions")

        var alerts = TransferAlerts()
        var finished = row
        finished.progress = 1
        finished.state = "seeding"
        _ = alerts.update([row])
        let notice = alerts.update([finished]).first!
        precondition(notice.type == .complete && notice.target != nil && notice.target != row.infoHash)
        var restored = finished
        restored.id = 900
        precondition(SwellNotice.identity(restored) == notice.target)
        restored.addedDate = "2026-01-02 10:00"
        precondition(SwellNotice.identity(restored) != notice.target)
        precondition(SwellNotice.action(SwellNotice.retry, on: finished) == nil)
        var failed = row
        failed.state = "error"
        guard case let .libraryCommand(ids, action, _) = SwellNotice.action(SwellNotice.retry, on: failed)
        else { preconditionFailure("Retry must target the failed transfer") }
        precondition(ids == "7" && action == "resume")
        let categories = SwellNotice.categories
        precondition(categories.count == 5 && categories.allSatisfy { !$0.actions.isEmpty })
        precondition(SwellMenuSummary.command(row, in: [failed]) == nil)
        var pending = row
        pending.pendingAction = "pausing"
        precondition(SwellMenuSummary.command(row, in: [pending]) == nil)
        guard case let .libraryCommand(_, command, _) = SwellMenuSummary.command(row, in: [row])
        else { preconditionFailure("Active transfers must have a pause action") }
        precondition(command == "pause")
        original.id = 8
        original.state = "paused"
        finished.id = 9
        state.torrents = [row, original, finished]
        state.statusDownRate = 16_384
        state.statusUpRate = 512
        let summary = SwellMenuSummary(state)
        precondition(summary.canPause && summary.canResume && summary.offsets(for: .all) == [0, 2, 1])
        precondition(summary.offsets(for: .downloading) == [0] && summary.offsets(for: .seeding) == [2])
        precondition(summary.offsets(for: .paused) == [1])
        precondition(summary.downloading == 1 && summary.seeding == 1 && !summary.description.contains(row.name))
        let store = GUIStore(initial: state)
        let host = NSHostingView(rootView: SwellStatusPopover(store: store))
        let size = host.fittingSize
        precondition(size.width >= 360 && size.width < 400 && size.height > 180 && size.height < 550)
        print("PASS: actionable notifications, stale identity guards and the live menu-bar popover")
        testDesktopTransitions(row: row, url: document)
        testNativeUpdates(row: row, file: file)
        testDesktopRowChanges()
        testMenuBar()
    }

    @MainActor private static func testMenuBar() {
        let icon = SwellMenuIcon.image
        precondition(icon.isTemplate && icon.accessibilityDescription == "Swell")
        for scale in [1, 2] {
            let width = Int(icon.size.width) * scale, height = Int(icon.size.height) * scale
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            bitmap.size = icon.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)!
            icon.draw(in: NSRect(origin: .zero, size: icon.size))
            NSGraphicsContext.restoreGraphicsState()
            // A resized app tile looks like a filled square when tinted.
            // Even at 1x the two wave strokes should be separate.
            var strokes = 0, inside = false
            for y in 0..<height {
                let opaque = bitmap.colorAt(x: width / 2, y: y)!.alphaComponent > 0.5
                if opaque && !inside { strokes += 1 }
                inside = opaque
            }
            precondition(strokes == 2 && !inside)
        }
        print("PASS: Swell menu bar template preserves two distinct waves at 1x and 2x")

        let rateLabel = SwellMenuRateLabel()
        let testButton = NSButton()
        testButton.title = ""
        rateLabel.update(testButton, down: 2048, up: 1024, visible: false)
        precondition(testButton.title.isEmpty && testButton.toolTip == nil)
        rateLabel.update(testButton, down: 2048, up: 1024, visible: true)
        precondition(testButton.title == " " + formatRate(2048))
        func unexpectedVisibilityCheck() -> Bool { preconditionFailure("Rechecking unchanged rates") }
        rateLabel.update(testButton, down: 2048, up: 1024, visible: unexpectedVisibilityCheck())
        rateLabel.update(testButton, down: 0, up: 3072, visible: false)
        precondition(testButton.title == " " + formatRate(2048))
        rateLabel.update(testButton, down: 0, up: 3072, visible: true)
        let replacement = NSButton()
        rateLabel.update(replacement, down: 0, up: 3072, visible: true)
        precondition(testButton.title.isEmpty && testButton.toolTip?.contains(formatRate(3072)) == true)
        precondition(replacement.toolTip == testButton.toolTip)
        print("PASS: invisible menu button defers rates until shown, including steady rates and a new button")

        let rates = SwellMenuRates()
        for n in 0..<900 {
            rates.record(down: Double(n) * 2, up: Double(n), now: Double(n) * 0.1)
        }
        precondition(rates.samples.count == 60 && rates.samples.first?.second == 30)
        precondition(rates.samples.last == .init(second: 89, down: 1798, up: 899))
        rates.record(down: .nan, up: 1, now: 90)
        rates.record(down: 1, up: -1, now: 91)
        rates.record(down: 1, up: 1, now: .infinity)
        precondition(rates.samples.last?.second == 89)
        rates.record(down: 0, up: 42, now: 104)
        precondition(rates.samples.count == 46 && rates.samples.dropLast().last?.second == 89,
                     "A sampling gap must not be filled with invented rates")
        rates.record(down: 0, up: 0, now: 200)
        precondition(rates.samples.count == 1)
        rates.record(down: 8, up: 9, now: 12)
        precondition(rates.samples == [.init(second: 12, down: 8, up: 9)])
        rates.clear()
        precondition(rates.samples.isEmpty)
        print("PASS: bounded menu rate samples handle bursts, missing ticks, sleep and clock changes")

        var state = GUIState()
        state.torrents = [
            Torrent(id: 1, name: "Idle seed", state: "seeding", progress: 1),
            Torrent(id: 2, name: "Quiet", state: "downloading"),
            Torrent(id: 3, name: "Paused", state: "paused"),
            Torrent(id: 4, name: "Serving", state: "seeding", progress: 1, uploadRate: 42),
            Torrent(id: 5, name: "Receiving", state: "downloading", downloadRate: 81),
            Torrent(id: 6, name: "Popular", state: "seeding", progress: 1, uploadRate: 510),
            Torrent(id: 7, name: "Offline", state: "waiting")
        ]
        let first = SwellMenuModel.Snapshot(state)
        precondition(first.summary.subtitle == "2 downloading · 3 seeding")
        precondition(SwellStatusPopover.listHeight(1) < SwellStatusPopover.listHeight(2))
        precondition(SwellStatusPopover.listHeight(0) < SwellStatusPopover.listHeight(2))
        precondition(SwellStatusPopover.listHeight(5) == SwellStatusPopover.listHeight(2_000))
        precondition(first.summary.offsets(for: .all) == [4, 5, 3, 1, 6, 0, 2])
        precondition(first.summary.offsets(for: .downloading) == [4, 1])
        precondition(first.summary.offsets(for: .seeding) == [5, 3, 0])
        precondition(first.summary.offsets(for: .paused) == [2])
        var partial = state
        partial.torrents[1].uploadRate = 64
        partial.torrents.append(Torrent(id: 8, name: "Partial", state: "selected", uploadRate: 150))
        let serving = SwellMenuSummary(partial)
        precondition(serving.offsets(for: .all) == [4, 5, 7, 1, 3, 6, 0, 2])
        precondition(serving.offsets(for: .seeding) == [5, 3, 0] && serving.offsets(for: .downloading) == [4, 1])
        state.torrents[0].uploadRate = 999
        let updated = SwellMenuModel.Snapshot(state, replacing: first)
        precondition(updated.summary.offsets(for: .all) == first.summary.offsets(for: .all),
                     "Do not move a pause button on a rate tick, even if the bridge coalesced several patches")
        precondition(SwellMenuModel.Snapshot(state).summary.offsets(for: .seeding) == [0, 5, 3])
        state.torrents[5].state = "paused"
        let paused = SwellMenuModel.Snapshot(state, replacing: updated)
        precondition(paused.summary.offsets(for: .paused) == [2, 5])
        var resting = state
        resting.torrents = [state.torrents[2], state.torrents[5]]
        precondition(SwellMenuSummary(resting).subtitle == "2 paused")
        state.torrents.swapAt(0, 3)
        let changed = SwellMenuModel.Snapshot(state, replacing: paused)
        precondition(changed.summary.offsets(for: .seeding) == [3, 0])
        var target = state.torrents[0]
        target.downloadDir = "/Volumes/Data/Files"
        guard case .copyMagnetLink(target.id) = SwellMenuSummary.command(target, in: [target], for: .copyMagnet),
              case .openInFinder(target.id) = SwellMenuSummary.command(target, in: [target], for: .reveal) else {
            preconditionFailure("The row menu must act on the displayed transfer")
        }
        var moved = target
        moved.downloadDir = "/Volumes/Other/Files"
        precondition(SwellMenuSummary.command(target, in: [moved], for: .reveal) == nil)
        var reused = target
        reused.addedDate += " replaced"
        var removing = target
        removing.pendingAction = "removing"
        for action in [SwellMenuSummary.Command.toggle, .copyMagnet, .reveal] {
            precondition(SwellMenuSummary.command(target, in: [reused], for: action) == nil)
            precondition(SwellMenuSummary.command(target, in: [removing], for: action) == nil)
            precondition(SwellMenuSummary.command(target, in: [], for: action) == nil)
        }
        print("PASS: live transfers lead on opening, rates preserve order and row actions reject stale transfers")

        state.torrents[0].name = String(repeating: "A very long transfer name", count: 15)
        state.activeSchedule = String(repeating: "Limited during working hours", count: 12)
        let store = GUIStore(initial: state)
        let model = SwellMenuModel(store)
        defer { model.stop() }
        let host = NSHostingView(rootView: SwellStatusPopover(store: store, model: model))
        let size = host.fittingSize
        precondition(size.width >= 360 && size.width < 400 && size.height <= 550)
        print("PASS: a full menu stays compact with long transfer and schedule names")
    }

    @MainActor private static func testDesktopRowChanges() {
        defer { LibraryRowTransition.clear() }
        var state = GUIState()
        state.torrents = (0..<5).map { i in
            Torrent(id: i, name: "Row \(i)", state: i == 0 || i == 3 ? "downloading" : "paused",
                    progress: 0.1, downloadDir: "/Volumes/One/Files")
        }
        var alerts = TransferAlerts(), reference = TransferAlerts()
        precondition(alerts.update(state.torrents).isEmpty && reference.update(state.torrents).isEmpty)
        var snapshot = SwellMenuModel.Snapshot(state)
        func publish(_ indices: [Int], expecting notices: [SwellNotice] = [],
                     skipped: [Torrent]? = nil, reuse: Bool = false) {
            LibraryRowTransition.record(from: skipped ?? snapshot.torrents, to: state.torrents, indices: indices)
            let actual = alerts.update(state.torrents)
            let next = SwellMenuModel.Snapshot(state, replacing: snapshot)
            if reuse {
                for filter in SwellMenuFilter.allCases {
                    precondition(LibraryIndex.sharesStorage(snapshot.summary.offsets(for: filter),
                                                           next.summary.offsets(for: filter)))
                }
            }
            LibraryRowTransition.clear()
            precondition(actual.map(\.type) == notices && reference.update(state.torrents) == actual)
            let expected = SwellMenuSummary(state)
            for filter in SwellMenuFilter.allCases {
                precondition(next.summary.offsets(for: filter) == expected.offsets(for: filter))
            }
            precondition(next.summary.description == expected.description)
            precondition(next.summary.canResume == expected.canResume && next.summary.canPause == expected.canPause)
            precondition(LibraryIndex.sharesStorage(state.torrents, next.torrents))
            snapshot = next
        }

        state.statusDownRate = 256
        state.torrents[0].progress = 0.2
        publish([0], reuse: true)
        // A shared drive stays unavailable through unrelated progress and
        // individual reconnects. Only a fresh outage gets a new alert.
        state.torrents[1].state = "waiting"
        state.torrents[2].state = "waiting"
        publish([1, 2], expecting: [.waiting])
        state.torrents[3].progress = 0.3
        publish([3], reuse: true)
        state.torrents[1].state = "paused"
        publish([1])
        state.torrents[1].state = "waiting"
        publish([1])
        state.torrents[1].state = "paused"
        state.torrents[2].state = "paused"
        publish([1, 2])
        state.torrents[2].state = "waiting"
        publish([2], expecting: [.waiting])
        state.torrents[2].downloadDir = "/Volumes/Two/Files"
        publish([2], expecting: [.waiting], reuse: true)
        state.torrents[1].state = "waiting"
        publish([1], expecting: [.waiting])
        state.torrents[4].pendingAction = "removing"
        publish([4])
        precondition(!snapshot.summary.canResume)

        // The last bridge delta does not cover the completion we missed.
        state.torrents[0].progress = 1
        state.torrents[0].state = "seeding"
        let skipped = state.torrents
        state.torrents[3].progress = 0.7
        publish([3], expecting: [.complete], skipped: skipped)
        state.torrents[3].state = "error"
        publish([3], expecting: [.stopped])
        state.torrents[3].addedDate = "replacement"
        state.torrents[3].state = "seeding"
        publish([3])
        print("PASS: sparse desktop notices and menu match full scans through stale patches, pending actions and drive changes")
    }

    @MainActor private static func testNativeUpdates(row: Torrent, file: TorrentFile) {
        func settle(_ condition: () -> Bool) {
            let end = Date(timeIntervalSinceNow: 3)
            while !condition(), Date() < end {
                _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
            }
            precondition(condition())
        }

        // All repeated status fields must leave the popover's row snapshot
        // alone. A burst of list patches needs only the last committed array.
        var paused = row
        paused.state = "paused"
        var initial = (0..<2048).map { index in
            var item = paused
            item.id = index + 10
            return item
        }
        initial.append(row)
        var newer = initial
        newer[2048].state = "seeding"
        var state = GUIState()
        state.torrents = initial
        state.selectedTorrentId = row.id
        state.detailTab = TransferTab.files.rawValue
        state.files = [file]
        let store = GUIStore(initial: state)
        store.libraryWindow.setCovered(true, in: store)
        precondition(store.libraryWindow.covered)
        let menu = SwellMenuModel(store)
        var refreshes = 0
        let observation = menu.$snapshot.dropFirst().sink { _ in refreshes += 1 }
        for tick in 1...500 {
            store.state.statusDownRate = Double(tick)
            store.state.statusUpRate = Double(tick)
            store.state.previewResult = String(tick)
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        precondition(refreshes == 0 && menu.snapshot.summary.downloading == 1)
        for tick in 0..<100 { store.state.torrents = tick.isMultiple(of: 2) ? initial : newer }
        settle { refreshes == 1 }
        let visible = SwellMenuModel.Items(torrents: menu.snapshot.torrents,
                                           offsets: menu.snapshot.summary.offsets(for: .seeding))
        precondition(visible.count == 1 && visible[0].id.matches(row) && visible[0].offset == 2048)
        precondition(menu.snapshot.summary.seeding == 1 && menu.snapshot.summary.canResume)
        store.state.torrents = []
        menu.stop()
        menu.stop()
        for tick in 0..<100 { store.state.torrents = tick.isMultiple(of: 2) ? initial : newer }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        precondition(refreshes == 1)
        observation.cancel()
        let reopened = SwellMenuModel(store)
        precondition(reopened.snapshot.summary.seeding == 1 && store.libraryWindow.covered)
        let reopenedObservation = reopened.$snapshot.dropFirst().sink { _ in refreshes += 1 }
        store.state.torrents = initial
        store.shutdown {}
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        precondition(refreshes == 1)
        reopenedObservation.cancel()
        print("PASS: menu updates independently of a covered library, coalesces 100 row patches and stops on close")

        let target = SwellQuickLookFile(row, file)!
        var hint = -1
        for tick in 0..<500 {
            state.statusUpRate = Double(tick)
            precondition(target.current(in: state, hint: &hint) && hint == 2048)
        }
        state.torrents.swapAt(0, 2048)
        precondition(target.current(in: state, hint: &hint) && hint == 0)
        state.torrents[0].addedDate += " changed"
        precondition(!target.current(in: state, hint: &hint))
        print("PASS: Quick Look reuses the current transfer position and revalidates identity after reordering")

        // A broad query should reuse all offsets during progress-only
        // patches. New progress and priority must still be visible.
        let files = (0..<8192).map { index in
            TorrentFile(index: index, path: "Folder/\(index).txt", size: 8192, progress: 0.25, priority: "normal")
        }
        let search = FileSearchIndex()
        search.query = "old query"
        let obsolete = search.key(for: files)
        let canceled = Task { await search.prepare(files, for: obsolete) }
        canceled.cancel()
        search.query = "FOLDER/"
        let key = search.key(for: files)
        precondition(key.useWorker && search.visibleRows(files, for: key) == nil)
        var done = false
        Task {
            await canceled.value
            await search.prepare(files, for: obsolete)
            precondition(search.visibleRows(files, for: obsolete) == nil)
            await search.prepare(files, for: key)
            done = true
        }
        settle { done }
        let original = search.visibleRows(files, for: key)!
        precondition(original.count == files.count && LibraryIndex.sharesStorage(original.source, files))
        var changed = files
        changed[8191].progress = 1
        changed[0].priority = "skip"
        for tick in 0..<500 {
            let input = tick.isMultiple(of: 2) ? files : changed
            let rows = search.visibleRows(input, for: key)!
            precondition(rows.samePositions(as: original) && LibraryIndex.sharesStorage(rows.source, input))
            precondition(rows.position(of: 8191) == 8191 && rows[8191].progress == input[8191].progress)
        }
        precondition(search.summary(files).selectedCount == 8192)
        precondition(search.summary(changed).selectedCount == 8191 && search.summary(changed).commonPriority == nil)
        search.query = "8191.txt"
        let narrow = search.key(for: changed)
        precondition(search.visibleRows(changed, for: narrow) == nil)
        done = false
        Task { await search.prepare(changed, for: narrow); done = true }
        settle { done }
        let one = search.visibleRows(changed, for: narrow)!
        precondition(one.count == 1 && one.position(of: 8191) == 0 && one.position(of: 0) == nil)
        precondition(one[0].index == 8191 && one[0].progress == 1)
        print("PASS: 8,192-file background filter canceled stale queries and reused live row offsets through 500 patches")

        // Track the same metainfo index across sparse and broad changes,
        // ascending and descending ties, and secondary sort descriptors.
        let sorted = FileSearchIndex()
        var batch = Array(files.prefix(257))
        func snapshot() -> TorrentFileTable {
            TorrentFileTable(transferID: row.id, torrent: row, files: sorted.rows(batch), multiple: true,
                             search: sorted, play: { _ in }, change: { _, _ in })
        }
        let coordinator = snapshot().makeCoordinator()
        let scroll = coordinator.make()
        let table = scroll.documentView as! TorrentFileTable.Table
        table.selectRowIndexes([23], byExtendingSelection: false)
        for ascending in [true, false] {
            table.sortDescriptors = [
                NSSortDescriptor(key: "Progress", ascending: ascending),
                NSSortDescriptor(key: "Priority", ascending: true)
            ]
            for cycle in 0..<48 {
                let updates = [1, 2, 8, 9, 17, 1][cycle % 6]
                for n in 0..<updates {
                    let i = (23 + cycle * 31 + n * 13) % batch.count
                    batch[i].progress = Double((cycle + n) % 9) / 8
                    batch[i].priority = (cycle + n).isMultiple(of: 3) ? "high" : "normal"
                }
                coordinator.update(snapshot(), table: table)
                let expected = batch.sorted { lhs, rhs in
                    if lhs.progress != rhs.progress { return ascending ? lhs.progress < rhs.progress : lhs.progress > rhs.progress }
                    if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
                    return lhs.index < rhs.index
                }
                precondition(batch.indices.allSatisfy { coordinator.file(at: $0)?.index == expected[$0].index })
                precondition(coordinator.file(at: table.selectedRow)?.index == 23)
            }
        }
        var alerts = TransferAlerts()
        var another = row
        another.id += 1
        var completed = row
        completed.progress = 1
        completed.state = "seeding"
        precondition(alerts.update([row]).isEmpty)
        precondition(alerts.update([another]).isEmpty)
        precondition(alerts.update([completed]).isEmpty)
        precondition(alerts.update([row]).isEmpty)
        precondition(alerts.update([completed]).map(\.type) == [.complete])
        print("PASS: 96 live file sorts match full sorting with stable selection and replaced notification IDs retire")
    }

    @MainActor private static func testDesktopTransitions(row: Torrent, url: URL) {
        func settle(_ condition: () -> Bool) {
            let end = Date(timeIntervalSinceNow: 3)
            while !condition(), Date() < end {
                _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
            }
            precondition(condition())
        }

        // Test an in-flight permission with no access to the user's real
        // notification center or defaults. Old completions cannot win.
        let suite = "dev.cps.cpstorrent.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var permissions = [CheckedContinuation<Bool, Never>]()
        let desktop = TorrentDesktop(defaults: defaults) {
            await withCheckedContinuation { permissions.append($0) }
        }
        desktop.setNotificationsEnabled(true)
        desktop.setNotificationsEnabled(true)
        settle { permissions.count == 1 }
        desktop.setNotificationsEnabled(false)
        desktop.setNotificationsEnabled(true)
        settle { permissions.count == 2 }
        permissions[0].resume(returning: true)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        precondition(desktop.requesting && !desktop.notificationsEnabled)
        desktop.stop()
        desktop.stop()
        permissions[1].resume(returning: true)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        precondition(!desktop.requesting && !desktop.notificationsEnabled && desktop.problem.isEmpty)
        precondition(!defaults.bool(forKey: TorrentDesktop.notificationsKey))
        print("PASS: repeated notification requests, superseded permissions and late authorization during shutdown")

        var replaced = row
        replaced.addedDate += " changed"
        precondition(SwellMenuSummary.command(row, in: [replaced]) == nil)
        precondition(SwellMenuSummary.command(row, in: []) == nil)
        var alerts = TransferAlerts()
        _ = alerts.update([row])
        replaced.state = "seeding"
        replaced.progress = 1
        precondition(alerts.update([replaced]).isEmpty)
        var moving = row
        moving.progress = 1
        moving.state = "moving"
        _ = alerts.update([row])
        precondition(alerts.update([moving]).isEmpty)
        precondition(alerts.update([moving]).isEmpty)
        var settled = moving
        settled.state = "seeding"
        settled.downloadDir += "/Complete"
        precondition(alerts.update([settled]).map(\.type) == [.complete])
        precondition(alerts.update([settled]).isEmpty)
        var restoredAlerts = TransferAlerts()
        precondition(restoredAlerts.update([moving]).isEmpty)
        precondition(restoredAlerts.update([settled]).isEmpty)

        let queue = TorrentOpenQueue()
        let old = GUIStore()
        old.state.pollActive = true
        old.state.torrents = [row]
        let controls = TorrentLibraryControls()
        let location = TorrentLocationFlow()
        let provider = SwellNativeActions(activate: {}, mounted: { _ in true })
        provider.connect(old, controls: controls, location: location, opens: queue)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        precondition(board.setString(url.absoluteString, forType: .fileURL))
        var requestError: NSString?
        provider.swellAdd(board, userData: nil, error: &requestError)
        precondition(requestError == nil)
        settle { queue.ready(in: old.state) }
        queue.enqueue(url)
        controls.showSearch = true
        precondition(!queue.ready(in: old, controls: controls, location: location))
        controls.showSearch = false
        controls.editor = .rules
        precondition(!queue.ready(in: old, controls: controls, location: location))
        controls.editor = nil
        precondition(queue.ready(in: old, controls: controls, location: location))
        queue.presentNext(in: old)
        precondition(old.state.showAddTorrent && old.state.addTorrentPath == url.path)
        queue.enqueue(url, in: old.state)
        let result = URL(string: "magnet:?xt=urn:btih:" + row.infoHash)!
        provider.enqueue(result, in: old)
        provider.enqueue(result, in: old)
        precondition(old.state.addTorrentPath == url.path && old.state.addMagnetLink.isEmpty)
        old.send(.hideAddTorrent)
        precondition(queue.ready(in: old.state))
        queue.presentNext(in: old)
        precondition(old.state.showAddTorrent && old.state.addMagnetLink == result.absoluteString)
        old.send(.hideAddTorrent)
        precondition(!queue.ready(in: old.state))
        print("PASS: an overlapping search result waits behind Finder without replacing or duplicating a draft")
        provider.swellInspect(board, userData: nil, error: &requestError)
        settle { old.state.selectedTorrentId == row.id }
        board.clearContents()
        let rootURL = url.deletingLastPathComponent().appendingPathComponent(row.name, isDirectory: true)
        precondition(board.setString(rootURL.absoluteString, forType: .fileURL))
        provider.swellLocate(board, userData: nil, error: &requestError)
        settle { location.choice != nil }
        precondition(requestError == nil && location.choice?.relinkOnly == true && old.state.libraryOperation.isEmpty)
        location.choice = nil
        location.didDismiss()
        print("PASS: real temporary pasteboard requests reach Add, inspect and verified Finder review handlers")

        var mounted = false
        var opened = 0
        let actions = SwellNativeActions(activate: { opened += 1 }, mounted: { _ in mounted })
        actions.connect(old, controls: controls, location: location, opens: queue)
        var retired = false
        Task {
            do {
                _ = try await actions.ready(controlling: true)
                preconditionFailure("An action cannot cross between library sessions")
            } catch is CancellationError { retired = true }
            catch { preconditionFailure(error.localizedDescription) }
        }
        settle { opened == 1 }
        let current = GUIStore()
        current.state.pollActive = true
        var failed = row
        failed.state = "error"
        current.state.torrents = [failed]
        let next = TorrentOpenQueue()
        actions.connect(current, controls: controls, location: location, opens: next)
        mounted = true
        settle { retired }
        actions.inspect(row, in: old)
        queue.enqueue(url)
        precondition(opened == 1 && !queue.ready(in: old.state))
        current.state.showSettings = true
        var blocked = false
        Task {
            do {
                _ = try await actions.ready(controlling: true)
                preconditionFailure("Do not apply a shortcut over Settings")
            } catch is SwellActionError { blocked = true }
            catch { preconditionFailure(error.localizedDescription) }
        }
        settle { blocked }
        current.state.showSettings = false
        precondition(actions.libraryControls(for: current) === controls && actions.libraryControls(for: old) == nil)
        actions.openInLibrary(.search, store: old)
        precondition(!controls.showSearch)
        actions.openInLibrary(.search, store: current)
        settle { controls.showSearch }
        controls.showSearch = false
        actions.openInLibrary(.add, store: old)
        precondition(!old.state.showAddTorrent && !current.state.showAddTorrent)
        actions.openInLibrary(.add, store: current)
        settle { current.state.showAddTorrent }
        actions.openInLibrary(.search, store: current)
        settle { actions.issue != nil }
        precondition(!controls.showSearch && current.state.showAddTorrent)
        actions.issue = nil
        current.send(.hideAddTorrent)
        print("PASS: menu bar Add reopens the owning library and won't overlap another review")
        var driveRequests = 0
        let listener = NotificationCenter.default.publisher(for: .torrentManageDrives).sink { event in
            if event.object as? GUIStore === current { driveRequests += 1 }
        }
        actions.openInLibrary(.drives, store: current)
        settle { driveRequests == 1 }
        listener.cancel()
        print("PASS: Search and Manage Drives open from Settings only in the owning library")
        var canceled = false
        let shortcut = Task {
            do {
                try await actions.review([url])
                preconditionFailure("A canceled shortcut cannot open a draft")
            } catch is CancellationError { canceled = true }
            catch { preconditionFailure(error.localizedDescription) }
        }
        shortcut.cancel()
        settle { canceled }
        precondition(!next.ready(in: current.state))
        print("PASS: duplicate opens, replaced library windows, active Settings and canceled Shortcuts")

        let reused = TorrentOpenQueue()
        reused.enqueue(url) // A cold URL event can arrive before onAppear.
        reused.bind(old)
        precondition(reused.ready(in: old, controls: controls, location: location))
        reused.bind(old)
        precondition(reused.ready(in: old.state))
        reused.close()
        reused.bind(current)
        precondition(!reused.ready(in: current.state))
        reused.enqueue(url)
        reused.presentNext(in: old)
        precondition(!old.state.showAddTorrent && reused.ready(in: current.state))
        reused.presentNext(in: current)
        precondition(current.state.showAddTorrent && current.state.addTorrentPath == url.path)
        current.send(.hideAddTorrent)
        precondition(!reused.ready(in: current.state))
        print("PASS: cold URL events survive mounting and a reused queue discards the old library’s drafts")

        let token = SwellNotice.identity(failed)
        var completed = false
        Task {
            await actions.handle(.stopped, action: SwellNotice.retry, key: token, requestID: "test")
            precondition(current.state.libraryOperation == "resume" && current.state.libraryIds == "7")
            current.state.libraryOperation = ""
            await actions.handle(.stopped, action: SwellNotice.retry, key: token, requestID: "test")
            precondition(current.state.libraryOperation.isEmpty)
            current.state.torrents = [replaced]
            await actions.handle(.stopped, action: SwellNotice.retry, key: token, requestID: "stale")
            precondition(current.state.libraryOperation.isEmpty)
            completed = true
        }
        settle { completed }
        var closingCount = 0
        let closing = NotificationCenter.default.publisher(for: .swellStoreClosing).sink { note in
            if note.object as? GUIStore === current { closingCount += 1 }
        }
        next.enqueue(url)
        precondition(next.ready(in: current.state))
        current.shutdown {}
        current.shutdown {}
        precondition(closingCount == 1 && !next.ready(in: current.state))
        precondition(!SwellStoreLifetime.active(current) && SwellStoreLifetime.active(old))
        closing.cancel()
        let before = opened
        var ignored = false
        Task {
            await actions.handle(.stopped, action: SwellNotice.retry, key: token, requestID: "closing")
            ignored = true
        }
        settle { ignored }
        precondition(opened == before && actions.issue == nil)
        print("PASS: notification replay, removed targets and idempotent early shutdown without reopening windows")

        let review = TorrentLocationFlow()
        let proposed = url.deletingLastPathComponent().appendingPathComponent("Moved")
        review.review([row], parent: proposed, in: old)
        review.chooseAgain()
        review.confirm(moveData: true)
        precondition(review.choice?.relinkOnly == true && old.state.libraryOperation.isEmpty)
        old.state.torrents = [replaced]
        review.confirm(moveData: false)
        precondition(review.choice != nil && old.state.libraryOperation.isEmpty)
        review.choice = nil
        review.didDismiss()
        old.state.torrents = [row]
        review.review([row], parent: proposed, in: old)
        review.confirm(moveData: false)
        precondition(old.state.libraryOperation == "drive-relink" && old.state.libraryIds == "7")
        old.state.libraryOperation = ""
        review.confirm(moveData: false)
        precondition(old.state.libraryOperation.isEmpty)
        review.didDismiss()
        precondition(!review.busy)
        print("PASS: Finder review blocks moves, stale replacements and repeated confirmation")

        let root = url.deletingLastPathComponent()
        let sources = TorrentSources(defaults: nil, cache: root.appendingPathComponent("Cache"))
        let watch = TorrentSource(kind: .folder, location: root.path)
        sources.save(watch)
        old.state.sourceCacheKeys = "[]"
        sources.start(store: old)
        precondition(sources.canCheckNow(watch))
        let replacement = GUIStore()
        replacement.state.pollActive = true
        replacement.state.sourceCacheKeys = "[]"
        sources.start(store: replacement)
        old.shutdown {}
        sources.stop(store: old)
        precondition(sources.canCheckNow(watch))
        replacement.shutdown {}
        replacement.state.pollActive = true
        sources.start(store: replacement)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        precondition(!sources.available && sources.checking.isEmpty && sources.health.isEmpty)
        precondition(old.state.sourceCacheKeys == "[]" && replacement.state.sourceCacheKeys == "[]")
        print("PASS: queued watcher scans and cache cleanup retire with their original library")
    }
}
