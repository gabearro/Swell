import Foundation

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
        precondition(alerts.update([one, two]) == [.init(title: "Download complete", message: "One")])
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
            .init(title: "Transfer stopped", message: "Two · Open Swell for details.")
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
        print("PASS: slow drive probes, rapid reconnects, replacement volumes and cancelled ejects")
    }
}
