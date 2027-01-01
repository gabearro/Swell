import AppKit
import Foundation
import SwiftUI

extension TorrentLibraryTests {
    @MainActor static func testTransferActivityLease() {
        let activity = TransferActivityLease()
        var row = Torrent(id: 1, state: "paused")
        let paused = row
        activity.update([])
        for state in ["paused", "queued", "waiting", "error", "idle", "selected", "seeding"] {
            row.state = state
            activity.update([row])
            precondition(activity.token == nil, state)
        }
        row.peerCount = 1
        activity.update([paused, row])
        guard let first = activity.token else { preconditionFailure("Seed with a connected peer") }
        for state in ["seeding", "idle", "selected", "checking", "moving", "downloading"] {
            row.state = state
            if state == "checking" { row.peerCount = 0 }
            activity.update([row, paused])
            precondition(activity.token === first, state)
        }
        activity.update([paused])
        precondition(activity.token == nil)
        row.state = "seeding"
        row.uploadRate = 2048
        activity.update([row])
        precondition(activity.token != nil && activity.token !== first)
        activity.update([])
        precondition(activity.token == nil)
        activity.update([row])
        activity.end()
        activity.end()
        precondition(activity.token == nil)
        print("PASS: one process activity for active transfers, released on idle and quit")
    }

    static func testTransferAlerts() {
        var alerts = TransferAlerts()
        var one = Torrent(id: 1, name: "One", state: "downloading", progress: 0.6,
                          downloadDir: "/Volumes/Travel SSD/Downloads")
        var two = Torrent(id: 2, name: "Two", state: "seeding", progress: 1,
                          downloadDir: "/Volumes/Travel SSD/Notes")
        let original = [one, two]
        var current = original
        precondition(LibraryIndex.sharesStorage(current, original))
        precondition(alerts.update(current).isEmpty)
        current[0].progress = 1
        precondition(!LibraryIndex.sharesStorage(current, original))
        precondition(alerts.update(current).isEmpty)
        one = current[0]
        one.state = "seeding"
        precondition(alerts.update([one, two]) == [.init(title: "Download complete", message: "One", type: .complete)])
        precondition(alerts.update([one, two]).isEmpty)
        two.state = "checking"
        precondition(alerts.update([one, two]).isEmpty)
        two.state = "seeding"
        precondition(alerts.update([two, one]).isEmpty)
        one.state = "waiting"
        two.state = "waiting"
        precondition(alerts.update([one, two]).map(\.title) == ["Drive unavailable"])
        precondition(alerts.update([two, one]).isEmpty)
        two.state = "error"
        precondition(alerts.update([two]) == [
            .init(title: "Transfer stopped", message: "Two · Open Swell for details.", type: .stopped)
        ])
        precondition(alerts.update([two]).isEmpty)
        two.state = "downloading"
        two.progress = 0.5
        precondition(alerts.update([two]).isEmpty)
        two.state = "paused"
        two.wantedBytes = 512
        two.wantedRemaining = 0
        precondition(alerts.update([two]).map(\.title) == ["Selected files complete"])
        precondition(alerts.update([two]).isEmpty)
        var restored = Torrent(id: 3, state: "downloading", progress: 0.5,
                               wantedProgress: 1, wantedBytes: 512, wantedRemaining: 0)
        var seed = Torrent(id: 4, name: "Original", state: "checking", seedSource: "file")
        precondition(alerts.update([restored, seed]).isEmpty)
        restored.state = "selected"
        seed.progress = 1
        seed.state = "seeding"
        precondition(alerts.update([restored, seed]).isEmpty)
        restored.state = "checking"
        seed.state = "error"
        precondition(alerts.update([restored, seed]).map(\.title) == ["Transfer stopped"])
        restored.state = "selected"
        precondition(alerts.update([restored]).isEmpty)
        restored.state = "downloading"
        restored.wantedProgress = 0.5
        restored.wantedRemaining = 512
        precondition(alerts.update([restored]).isEmpty)
        restored.wantedProgress = 1
        restored.wantedRemaining = 0
        precondition(alerts.update([restored]).isEmpty)
        restored.state = "selected"
        precondition(alerts.update([restored]).map(\.title) == ["Selected files complete"])
        print("PASS: completion, automatic pause, restored selections, original seeds and coalesced drive alerts")
    }

    @MainActor static func testTorrentDrives() {
        testTransferActivityLease()
        testTransferAlerts()
        testDriveProbes()
        testDriveIndex()
        testDriveManagement()
        testDriveLayouts()
        let mount = "/Volumes/Travel SSD"
        let uuid = "12345678-4321-1234-AbCd-000000000001"
        let external = TorrentDrive.Capacity(uuid: uuid, name: "Travel SSD", free: 600, total: 10_000)
        let local = TorrentDrive.Capacity(uuid: "local", name: "Internal", free: 9_000, total: 10_000)
        var row = Torrent(id: 1, state: "downloading", totalSize: 10_000, wantedBytes: 1_000,
                          wantedRemaining: 700, downloadDir: mount + "/Torrents",
                          driveId: "1234567843211234ABCD000000000001", allocatedBytes: 300)
        precondition(TorrentDrive.additionalBytes(row) == 700)
        row.allocatedBytes = 200
        precondition(TorrentDrive.additionalBytes(row) == 700)
        row.allocatedBytes = 1_000
        precondition(TorrentDrive.additionalBytes(row) == 0)
        row.allocatedBytes = 500
        precondition(TorrentDrive.additionalBytes(row) == 500)
        var source = row
        source.seedSource = "file"
        precondition(TorrentDrive.additionalBytes(source) == 0)

        var waiting = row
        waiting.id = 2
        waiting.state = "waiting"
        waiting.downloadDir = mount
        let paused = Torrent(id: 3, state: "paused", downloadDir: mount)
        let other = Torrent(id: 4, state: "downloading", downloadDir: mount + " 1/Torrents")
        let moving = Torrent(id: 5, state: "moving", downloadDir: mount)
        let checking = Torrent(id: 6, state: "checking", downloadDir: mount + "/Elsewhere")
        let startup = Torrent(id: 7, state: "seeding", downloadDir: "/Users/example/Downloads")
        let rows = [row, waiting, paused, other, moving, checking, startup]
        precondition(TorrentDrive.activeIDs(rows, at: mount) == [1, 6])
        precondition(TorrentDrive.activeIDs(rows, at: "/") == [])
        precondition(TorrentDrive.activeIDs(rows, at: mount + " 1") == [4])

        var probes = [String: Int]()
        let drives = TorrentDrive.scan(rows, defaultFolder: "") { path in
            probes[path, default: 0] += 1
            if path == mount { return external }
            if path == "/" { return local }
            return nil
        }
        precondition(probes == [mount: 1, "/": 1, mount + " 1": 1])
        precondition(drives.count == 3 && drives[0].name == "Travel SSD" && drives[0].count == 5)
        precondition(drives[0].low && drives[0].needed == 1_000 && drives[0].waiting == [2])
        precondition(drives[0].summary == "400 B more space needed")
        precondition(drives[1].capacity == nil && drives[1].path == mount + " 1")
        precondition(drives[2].capacity == local && !drives[2].low)

        let replaced = TorrentDrive.scan([waiting], defaultFolder: "") { _ in local }
        precondition(replaced[0].capacity == nil && replaced[0].waiting.isEmpty)
        precondition(replaced[0].unavailableLabel == "Different drive")
        precondition(replaced[0].summary.contains("Reconnect the original drive"))
        var noID = external
        noID.uuid = ""
        let unidentified = TorrentDrive.scan([waiting], defaultFolder: "") { _ in noID }
        precondition(unidentified[0].capacity == nil && unidentified[0].waiting.isEmpty)
        precondition(unidentified[0].unavailableLabel == "Check drive")
        var unknown = paused
        unknown.spacePending = true
        let unknownDrive = TorrentDrive.scan([unknown], defaultFolder: "") { _ in external }[0]
        precondition(unknownDrive.pending == 1 && unknownDrive.allocation.contains("unknown"))
        precondition(!unknownDrive.summary.contains("free after"))
        let mixed = TorrentDrive.scan([row, unknown, paused, source], defaultFolder: "") { _ in external }[0]
        precondition(mixed.count == 4 && mixed.needed == 500 && mixed.pending == 1)
        precondition(mixed.allocation.contains("At least 500 B") && mixed.summary.hasPrefix("Up to 100 B"))
        let ejecting = TorrentDrive.scan([waiting], defaultFolder: "", ejecting: [mount]) { _ in
            preconditionFailure("An ejecting drive must not be probed or resumed.")
        }
        precondition(ejecting[0].capacity == nil && ejecting[0].waiting.isEmpty)
        precondition(ejecting[0].unavailableLabel == "Drive offline")
        let empty = TorrentDrive.scan([], defaultFolder: mount + "/Downloads") { path in
            precondition(path == mount)
            return external
        }
        precondition(empty[0].count == 0 && !empty[0].low)
        var calls = 0
        let missing = TorrentDrive.scan(Array(repeating: waiting, count: 10_000), defaultFolder: "") { _ in
            calls += 1
            return nil
        }
        precondition(calls == 1 && missing.count == 1 && missing[0].count == 10_000)
        precondition(missing[0].capacity == nil && missing[0].waiting.isEmpty)
        print("PASS: drive demand, mount isolation, recovery and large library probe counts")
    }

    @MainActor private static func testDriveLayouts() {
        // Force a compact viewport, even if a future sheet asks for a
        // larger ideal size. Both action bars must stay outside the scroll.
        func check<V: View>(_ view: V, overflowing: Bool = false) {
            let size = NSSize(width: 410, height: 310)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.contentView = nil; window.close() }
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            window.contentView = host
            host.setFrameSize(size)
            for _ in 0..<2 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
            }
            func body(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                for child in view.subviews {
                    if let scroll = body(child) { return scroll }
                }
                return nil
            }
            guard let scroll = body(host), let doc = scroll.documentView else {
                preconditionFailure("Missing drive sheet scroll area")
            }
            let frame = host.convert(scroll.bounds, from: scroll)
            precondition(!window.isVisible && host.bounds.size == size)
            precondition(frame.minX >= -1 && frame.maxX <= size.width + 1)
            precondition(frame.minY >= 24 && frame.maxY <= size.height - 24)
            precondition(doc.frame.width <= size.width + 1)
            if overflowing { precondition(doc.frame.height > frame.height) }
        }

        let store = GUIStore()
        let monitor = TorrentDriveMonitor { _, _, _ in [] }
        check(TorrentDriveManager(store: store, monitor: monitor, display: .constant(
            TorrentDriveDisplay(drives: monitor.drives, report: monitor.report))))
        let name = String(repeating: "Field recordings ", count: 8)
        store.state.torrents = (1...24).map { id in
            Torrent(id: id, name: "\(name)\(id).mov", infoHash: String(format: "%040x", id),
                    state: "paused", totalSize: 1_000, pieceCount: 1, downloadDir: "/private/tmp/Originals")
        }
        let parent = URL(fileURLWithPath: "/private/tmp/Archive/\(name)", isDirectory: true)
        for relink in [false, true] {
            let plan = TorrentLocationPlan(rows: store.state.torrents, parent: parent, relinkOnly: relink)
            check(TorrentLocationSheet(store: store, location: TorrentLocationFlow(), choice: plan), overflowing: true)
        }
        print("PASS: drive and relink sheets keep controls visible with a narrow viewport and long paths")
    }

    @MainActor private static func testDriveManagement() {
        let volume = "12345678-4321-1234-AbCd-000000000001"
        let stable = TorrentDrive.uuid(volume)
        let original = "/Volumes/Travel"
        let returned = "/Volumes/Travel 1"
        let other = "/Volumes/Travel Clone"
        var waiting = Torrent(id: 1, name: "Archive", infoHash: String(repeating: "ab", count: 20),
                              state: "waiting", totalSize: 1_000, wantedBytes: 800, wantedRemaining: 300,
                              downloadDir: original + "/Jobs/A", driveId: stable, allocatedBytes: 600)
        let external = TorrentDrive.Capacity(uuid: volume, name: "Travel", free: 500, total: 10_000)
        let internalDisk = TorrentDrive.Capacity(uuid: "local", name: "Internal", free: 10_000, total: 50_000)
        let match = TorrentDrive.scan([waiting], defaultFolder: "", mounted: [returned: volume]) { _ in nil }
        precondition(match[0].matchedMount == returned && match[0].waiting.isEmpty)
        let request = try! JSONDecoder().decode([String: String].self, from: Data(match[0].request().utf8))
        precondition(request == ["path": original, "to": returned, "volume": stable])
        let clone = TorrentDrive.scan([waiting], defaultFolder: "", mounted: [returned: volume, other: stable]) { _ in nil }
        precondition(clone[0].matchedMount == nil)
        let eject = TorrentDrive.scan([waiting], defaultFolder: "", ejecting: [returned],
                                      mounted: [returned: volume]) { _ in nil }
        precondition(eject[0].matchedMount == nil)
        var unidentified = waiting
        unidentified.driveId = ""
        let loose = TorrentDrive.scan([unidentified], defaultFolder: "", mounted: [returned: volume]) { _ in nil }
        precondition(loose[0].matchedMount == nil)
        let unpinned = TorrentDrive.scan([unidentified], defaultFolder: "") { _ in external }
        precondition(unpinned[0].waiting.isEmpty)

        waiting.completion.folder = "/Users/example/Finished"
        let routed = TorrentDrive.scan([waiting], defaultFolder: "") { path in
            path == "/" ? internalDisk : external
        }
        let source = routed.first { $0.path == original }!
        let destination = routed.first { $0.path == "/" }!
        precondition(source.needed == 200 && source.reserve == 0 && destination.needed == 800)
        precondition(destination.incoming == 800 && destination.forecast?.contains("800 B") == true)
        precondition(destination.waiting.isEmpty && source.waiting == [1])
        waiting.completion.folder = original + "/Finished"
        waiting.completion.driveID = stable
        var rows = [waiting]
        for i in [2, 3] {
            var next = waiting
            next.id = i
            next.wantedBytes = Double(i * 500)
            next.wantedRemaining = 0
            rows.append(next)
        }
        let same = TorrentDrive.scan(rows, defaultFolder: "") { _ in external }
        precondition(same.count == 1 && same[0].count == 3 && same[0].needed == 200)
        precondition(same[0].reserve == 2_500 && same[0].peak == 2_700 && same[0].low)
        precondition(same[0].forecast?.contains("A move may need") == true)
        let plan = TorrentLocationPlan(rows: [waiting], parent: URL(fileURLWithPath: returned),
                                       relinkOnly: true)
        precondition(!plan.canMove)
        guard case let .libraryCommand(ids, operation, value) = plan.action(moveData: true) else {
            preconditionFailure("A checked relink cannot select Move Data.")
        }
        precondition(ids == "1" && operation == "drive-relink" && value == returned)
        let sample = """
        {"root":"/Volumes/Travel","phase":"ready","message":"","waiting":0,"remounting":"",
         "ticket":42,"generation":7,"reviewTicket":11,
         "running":false,"cancelling":false,"total":3,"checked":1,"skipped":0,
         "missing":0,"changed":1,"moved":1,"issues":[
          {"id":5,"kind":"moved","detail":"Verified","parent":"/known"}]}
        """
        let report = TorrentDriveReport.decode(sample)!
        precondition(report.reviewTicket == 11)
        precondition(report.visited == 3 && !report.active && report.status.contains("Finder"))
        precondition(report.issues.first?.parent == "/known" && TorrentDriveReport.decode("{}") == nil)
        let end = try! JSONSerialization.jsonObject(with: Data(report.endRequest().utf8)) as! [String: Any]
        precondition(end["ticket"] as? Int == 42 && end["path"] as? String == original)
        var first = waiting
        first.pieceCount = 1
        var second = first
        second.id = 2
        second.name = "Other"
        let parent = URL(fileURLWithPath: returned, isDirectory: true)
        let batch = TorrentLocationPlan(rows: [first, second], parent: parent)
        precondition(batch.canCheckBatch && batch.matches([second, first]))
        precondition(!batch.matches([first]) && !batch.matches([first, first]))
        var stale = second
        stale.addedDate = "new import"
        precondition(!batch.matches([first, stale]))
        stale = second
        stale.pendingAction = "removing"
        precondition(!batch.matches([first, stale]))
        stale = second
        stale.id = first.id
        precondition(!TorrentLocationPlan(rows: [first, stale], parent: parent).matches([first, second]))
        precondition(batch.matches([first, second]))
        second.infoHash = ""
        precondition(!batch.matches([first, second]))
        precondition(!TorrentLocationPlan(rows: [first, second], parent: parent).canCheckBatch)
        let store = GUIStore()
        let replacement = GUIStore()
        store.state.driveReport = sample
        let monitor = TorrentDriveMonitor { _, _, _ in [] }
        monitor.start(store)
        precondition(monitor.isCurrent(store) && monitor.report == report)
        monitor.start(replacement)
        SwellStoreLifetime.close(store)
        precondition(monitor.isCurrent(replacement) && monitor.report == nil)
        replacement.state.driveReport = sample
        precondition(monitor.report == report)
        SwellStoreLifetime.close(replacement)
        monitor.start(replacement)
        precondition(!monitor.isCurrent(replacement) && monitor.report == nil && monitor.drives.isEmpty)
        print("PASS: volume identity, clone rejection, cross-drive forecasts, copy reserve and verified relink")
    }

    private static func testDriveIndex() {
        defer { LibraryRowTransition.clear() }
        precondition(TorrentDrive.root("/Volumes/") == "/")
        precondition(TorrentDrive.root("/Volumes//") == "/")
        precondition(TorrentDrive.root("/Volumes//Local Disk//Jobs") == "/Volumes/Local Disk")
        precondition(TorrentDrive.root("/Volumes/動画 🗂/Jobs") == "/Volumes/動画 🗂")
        precondition(TorrentDrive.root("/Volumes/動画 🗂") == "/Volumes/動画 🗂")
        let mount = "/Volumes/Travel"
        let volume = "12345678-4321-1234-AbCd-000000000001"
        var disk = TorrentDrive.Capacity(uuid: volume, name: "Travel", free: 8e9, total: 10e9)
        let mac = TorrentDrive.Capacity(uuid: "", name: "Internal", free: 2e9, total: 4e9)
        let count = 12_288
        let size = TorrentDriveChanges.blockSize
        let snapshot = TorrentDriveProbes.Snapshot(ejecting: [], interrupted: [:])
        var row = Torrent(state: "downloading", wantedBytes: 2_000, wantedRemaining: 500,
                          downloadDir: mount + "/Jobs", driveId: TorrentDrive.uuid(volume))
        var rows = [Torrent]()
        for i in 0..<count {
            row.id = i
            row.wantedBytes = Double(2_000 + i)
            row.completion = i.isMultiple(of: 2)
                ? TransferDestination(folder: mount + "/Finished", driveID: volume)
                : TransferDestination(folder: "/Downloads")
            rows.append(row)
        }
        var source = TorrentDriveChanges()
        var index = TorrentDriveIndex()
        var probes = 0
        func read(_ path: String) -> TorrentDrive.Capacity? {
            probes += 1
            return path == mount ? disk : mac
        }
        func scan(_ changed: Set<Int>?, rows: [Torrent]) -> [TorrentDrive] {
            probes = 0
            let result = index.scan(rows, defaultFolder: "", changed: changed, snapshot: snapshot,
                                    mounted: [:], read: read)
            precondition(probes == 2)
            return result
        }
        precondition(source.update(rows, defaultFolder: ""))
        let first = scan(source.take(), rows: rows)
        let external = first.first { $0.path == mount }!
        precondition(index.rowsExamined == count && external.needed == Double(count * 500))
        precondition(external.reserve == Double(4_000 + 2 * count - 6))
        // A hidden window or an idle timer does not require fresh row work.
        // Capacity and drive identity must still come from this probe.
        precondition(!source.update(rows, defaultFolder: ""))
        disk.free = 0
        let low = scan(source.take(), rows: rows)
        precondition(index.rowsExamined == 0 && low.first?.low == true)
        disk.free = 8e9
        func edit(_ i: Int, _ change: (inout Torrent) -> Void) -> Bool {
            let prior = rows
            change(&rows[i])
            LibraryRowTransition.record(from: prior, to: rows, indices: [i])
            return source.update(rows, defaultFolder: "")
        }
        precondition(!edit(7) { $0.downloadRate = 999 })
        precondition(scan(source.take(), rows: rows) == first && index.rowsExamined == 0)
        precondition(!edit(7) { $0.wantedRemaining = 1 })
        let previous = rows
        let previousChanges = source.take()
        precondition(previousChanges == [0])
        // A later edit can arrive while a probe is still processing the first.
        precondition(edit(count - 2) { $0.completion = TransferDestination(folder: "/Elsewhere") })
        precondition(edit(8) { $0.state = "waiting" })
        let partial = scan(previousChanges, rows: previous)
        precondition(index.rowsExamined == size)
        precondition(partial.first { $0.path == mount }!.needed == external.needed - 499)
        let changed = scan(source.take(), rows: rows)
        precondition(index.rowsExamined == 2 * size)
        precondition(changed == TorrentDrive.scan(rows, defaultFolder: "", read: read))
        let checked = changed.first { $0.path == mount }!
        precondition(checked.waiting == [8] && checked.reserve == external.reserve - 4)
        disk.uuid = String(repeating: "F", count: 32)
        let replacement = scan(source.take(), rows: rows).first { $0.path == mount }!
        precondition(replacement.capacity == nil && replacement.waiting.isEmpty && index.rowsExamined == 0)
        disk.uuid = volume
        let recovered = scan(source.take(), rows: rows)
        precondition(recovered == changed && index.rowsExamined == 0)
        // No validated transition for an editor replacement. Rebuild every
        // block once, retaining the new library as the next safe baseline.
        LibraryRowTransition.clear()
        rows[800].spacePending = true
        precondition(source.update(rows, defaultFolder: ""))
        let replaced = scan(source.take(), rows: rows)
        precondition(index.rowsExamined == count && replaced.first { $0.path == mount }!.pending == 1)
        precondition(scan(source.take(), rows: rows) == replaced && index.rowsExamined == 0)
        print("PASS: idle drive probes read no rows, indexed changes stay bounded and skipped frames rebuild safely")
    }

    private static func testDriveProbes() {
        let mount = "/Volumes/Test SSD"
        let now = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let drive = TorrentDrive.Capacity(uuid: "ab-cd", name: "Test SSD", free: 500, total: 1_000)
        let replacement = TorrentDrive.Capacity(uuid: "FFFF", name: drive.name, free: 500, total: 1_000)
        let downloading = Torrent(id: 1, state: "downloading", downloadDir: mount + "/work", driveId: "ABCD")
        var checking = downloading
        checking.id = 2
        checking.state = "checking"
        var paused = downloading
        paused.id = 3
        paused.state = "paused"
        let rows = [downloading, checking, paused]
        var probes = TorrentDriveProbes()
        func scan(_ snapshot: TorrentDriveProbes.Snapshot, _ rows: [Torrent],
                  on capacity: TorrentDrive.Capacity) -> [Int] {
            TorrentDrive.scan(rows, defaultFolder: "", ejecting: snapshot.ejecting,
                              interrupted: snapshot.interrupted) { _ in capacity }.flatMap(\.waiting)
        }

        // A slow probe completes even when several periodic ticks overlap.
        precondition(probes.begin(now: now) != nil)
        for seconds in [20, 40, 60] {
            precondition(probes.begin(periodic: true, now: now.addingTimeInterval(Double(seconds))) == nil)
        }
        let slow = probes.finish()
        precondition(slow.publish && !slow.refresh)
        precondition(probes.begin(now: now) != nil)
        precondition(probes.begin(now: now) == nil && probes.begin(now: now) == nil)
        let coalesced = probes.finish()
        precondition(coalesced.publish && coalesced.refresh)
        // A superseded response arriving before the debounce timer must
        // wait for that timer, rather than continuously launching probes.
        let editing = probes.begin(now: now)!
        probes.invalidate(debounced: true)
        probes.invalidate(debounced: true)
        precondition(probes.isCurrent(editing))
        let deferred = probes.finish(editing)
        precondition(!deferred.publish && !deferred.refresh && !probes.isCurrent(editing))
        let slowEditing = probes.begin(now: now)!
        probes.invalidate(debounced: true)
        precondition(probes.begin(now: now) == nil)
        let overdue = probes.finish(slowEditing)
        precondition(!overdue.publish && overdue.refresh)

        // Disconnect twice before the stop acknowledgement. A stale report
        // from the intervening mount must never resume the second disconnect.
        precondition(probes.unmount(mount, rows: rows, now: now) == [1, 2])
        precondition(probes.unmount(mount, rows: rows, now: now).isEmpty)
        let blocked = probes.begin(now: now)!
        precondition(scan(blocked, rows, on: drive).isEmpty)
        probes.mount(mount)
        let stale = probes.finish()
        precondition(!stale.publish && stale.refresh)
        let first = probes.begin(now: now)!
        precondition(scan(first, rows, on: drive) == [1, 2])
        precondition(probes.unmount(mount, rows: rows, now: now) == [1, 2])
        precondition(probes.begin(periodic: true, now: now) == nil)
        let cancelled = probes.finish()
        precondition(!cancelled.publish && cancelled.refresh)
        let second = probes.begin(now: now)!
        precondition(scan(second, rows, on: drive).isEmpty && probes.finish().publish)
        probes.mount(mount)
        let replug = probes.begin(now: now)!
        precondition(scan(replug, rows, on: replacement).isEmpty)
        checking.state = "paused"
        var newJob = downloading
        newJob.id = 4
        let changed = [downloading, checking, paused, newJob]
        precondition(scan(replug, changed, on: drive) == [1])
        precondition(probes.finish().publish)
        let steady = probes.begin(now: now)!
        precondition(steady.interrupted.isEmpty && scan(steady, changed, on: drive).isEmpty)
        precondition(probes.finish().publish)

        // A cancelled eject can recover on the next timer without didMount.
        precondition(probes.unmount(mount, rows: rows, now: now) == [1, 2])
        let retry = probes.begin(periodic: true, now: now.addingTimeInterval(40))!
        precondition(scan(retry, rows, on: drive) == [1, 2])
        precondition(probes.finish().publish)

        // Two drives can return in either order. Ignore a job moved to
        // another path even if the destination has the same volume UUID.
        let otherMount = "/Volumes/Test SSD 1"
        var moved = downloading
        moved.downloadDir = otherMount
        newJob.downloadDir = otherMount
        precondition(probes.unmount(mount, rows: rows, now: now) == [1, 2])
        precondition(probes.unmount(otherMount, rows: [newJob], now: now) == [4])
        probes.mount(otherMount)
        let otherFirst = probes.begin(now: now)!
        precondition(scan(otherFirst, [moved, newJob], on: drive) == [4])
        precondition(probes.finish().publish)
        probes.mount(mount)
        let originalLast = probes.begin(now: now)!
        precondition(scan(originalLast, rows + [newJob], on: drive) == [1, 2])
        precondition(probes.finish().publish)
        // An unresponsive filesystem may leave its original read blocked.
        // Permit one replacement and ignore both late and duplicate replies.
        let hung = probes.begin(now: now, uptime: 100)!
        precondition(probes.begin(periodic: true, now: now, uptime: 180) == nil)
        let retrying = probes.begin(periodic: true, now: now, uptime: 200)!
        precondition(retrying.replacement && retrying.generation != hung.generation)
        precondition(probes.isCurrent(retrying) && !probes.isCurrent(hung))
        precondition(probes.begin(periodic: true, now: now, uptime: 300) == nil)
        let ignored = probes.finish(hung)
        precondition(!ignored.publish && !ignored.refresh)
        precondition(probes.finish(retrying).publish && !probes.finish(retrying).publish)
        let removed = probes.begin(now: now, uptime: 310)!
        precondition(probes.unmount(mount, rows: rows, now: now) == [1, 2])
        let replacementRead = probes.begin(now: now, uptime: 341)!
        precondition(replacementRead.replacement && replacementRead.ejecting == [mount])
        precondition(probes.finish(replacementRead).publish && !probes.finish(removed).publish)
        probes.mount(mount)
        let recovered = probes.begin(now: now, uptime: 342)!
        precondition(scan(recovered, rows, on: drive) == [1, 2])
        precondition(probes.finish(recovered).publish)
        print("PASS: slow drive probes, rapid reconnects, replacement volumes and cancelled ejects")
    }
}
