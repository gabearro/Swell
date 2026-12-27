import Foundation
import AppKit
import SwiftUI

@MainActor private final class DiscoveryPaneFixture: ObservableObject {
    @Published var query = ""
    @Published var visible = true
}

private struct DiscoveryPaneMount: View {
    @ObservedObject var fixture: DiscoveryPaneFixture
    let store: GUIStore
    let reader: DhtCatalogReader<DhtSearchResponse>
    var body: some View {
        let visible = fixture.visible
        DhtSearchPane(store: store, query: $fixture.query, includeFiles: .constant(false), grouped: .constant(true),
            isVisible: { visible }, review: { _ in preconditionFailure("Unexpected review") }, read: reader)
            .frame(width: 670, height: 480)
    }
}

extension TorrentLibraryTests {
    @MainActor private static func testDiscoveryLayout() {
        let long = String(repeating: "Coastal Research ", count: 20)
        func result(_ name: String, file: String?, width: CGFloat) -> CGSize {
            let row = TorrentSearchRow(icon: "folder", title: name,
                detail: "97.12 TiB · 67,893 files · 112233445566…", indexed: Date(),
                availability: "Stale · ≈ 54,561 seeds · 55,234 peers", matchingFile: file)
            return NSHostingController(rootView: row).sizeThatFits(in: CGSize(width: width, height: 500))
        }
        for width: CGFloat in [480, 640, 880] {
            let short = result("Archive", file: "Map.pdf", width: width)
            let dense = result(long, file: long + "/Map.pdf", width: width)
            let plain = result(long, file: nil, width: width)
            precondition(dense.width <= width && dense.height == short.height,
                         "Long titles or file paths expanded a result at \(width) pt")
            precondition(dense.height > plain.height && dense.height - plain.height < 24)
        }
        let feed = TorrentSource(name: String(long.prefix(100)))
        let searches = DiscoverySearches(preferences: DiscoveryFixturePreferences()) { _ in
            preconditionFailure("Layout must not trigger notifications")
        }
        let panel = DiscoverySavedPanel(searches: searches, current: nil, feeds: [feed], open: { _ in })
        func fit() -> CGSize {
            NSHostingController(rootView: panel).sizeThatFits(in: CGSize(width: 380, height: 1000))
        }
        for i in 1...5 { searches.add(DiscoveryBookmark("\(i) \(long)", source: .feed(feed.id))!) }
        let full = fit()
        for i in 6..<DiscoverySearches.limit { searches.add(DiscoveryBookmark("\(i) \(long)", source: .library)!) }
        let many = fit()
        precondition(full.width <= 380 && full.height < 450 && many == full,
                     "Saved searches should scroll within the popover. Five \(full), many \(many)")
        searches.add(DiscoveryBookmark("At the limit", source: .library)!)
        let capped = fit()
        // The extra line at the limit explains how to make room.
        precondition(capped.width == full.width && capped.height > full.height && capped.height < full.height + 50,
                     "Unexpected saved search limit notice size. Five \(full), limit \(capped)")
        print("PASS: discovery rows keep titles and paths on one line and saved searches scroll after five rows")
    }

    @MainActor static func testMountedDiscovery() throws {
        _ = NSApplication.shared
        let store = GUIStore()
        let fixture = DiscoveryPaneFixture()
        var queries = [String](), sent = [String]()
        let reader = DhtCatalogReader<DhtSearchResponse> { _, payload in
            let request = try! JSONSerialization.jsonObject(with: Data(payload.utf8)) as! [String: Any]
            let data = request["data"] as! [String: Any]
            queries.append(data["query"] as! String)
            sent.append(request["token"] as! String)
        }
        let host = NSHostingView(rootView: DiscoveryPaneMount(fixture: fixture, store: store, reader: reader))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 670, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        func wait(_ complete: () -> Bool, line: UInt = #line) {
            let end = Date().addingTimeInterval(3)
            repeat {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            } while !complete() && Date() < end
            precondition(complete(), "Timed out at \(line) after \(queries)")
        }
        wait { reader.busy }
        fixture.visible = false
        wait { !reader.busy }
        fixture.query = "one"
        fixture.visible = true
        wait { queries.count == 2 }
        fixture.query = "two"
        wait { queries.count == 3 }
        fixture.query = "one"
        wait { queries.count == 4 }
        precondition(queries == ["", "one", "two", "one"])
        let packet = try JSONSerialization.data(withJSONObject: [
            ["token": sent[2], "error": "Old error", "data": [:]],
            ["token": sent[3], "error": "", "data": ["results": [], "revision": "new"]]
        ])
        store.connectionRepliesEvents.send(packet)
        wait { !reader.busy }
        precondition(reader.error.isEmpty)
        fixture.query = "last"
        wait { reader.busy }
        SwellStoreLifetime.close(store)
        wait { !reader.busy }
        precondition(queries == ["", "one", "two", "one", "last"])
        print("PASS: mounted discovery pauses while hidden and retires switched and closed requests")
    }
}

private extension DhtSearchPage {
    mutating func apply(_ fields: [String: Any], requested: DhtQuery, current: DhtQuery) -> Bool {
        apply(DhtSearchResponse(fields), requested: requested, current: current)
    }
}

private extension DiscoverySearches {
    func recordIndex(_ rows: [DhtSearchHit], for probe: Probe) {
        recordIndex(DiscoveryIndexMatches(rows, search: probe.search), for: probe)
    }
}

private final class DiscoveryFixturePreferences: UserDefaults {
    var records: [String: Data] = [:]
    override func data(forKey key: String) -> Data? { records[key] }
    override func removeObject(forKey key: String) { records[key] = nil }
    override func set(_ value: Any?, forKey key: String) { records[key] = value as? Data }
}

extension TorrentLibraryTests {
    @MainActor private static func testDiscoveryReader() throws {
        let store = GUIStore()
        var sent = [String]()
        var delivered = [Int]()
        let reader = DhtCatalogReader<Int> { owner, payload in
            precondition(owner === store)
            let request = try! JSONSerialization.jsonObject(with: Data(payload.utf8)) as! [String: Any]
            precondition(request["operation"] as? String == "index-search")
            sent.append(request["token"] as! String)
        }
        func read() {
            reader.request(store, data: ["query": "edition"], transform: {
                precondition(!Thread.isMainThread)
                return $0["count"] as! Int
            }) {
                precondition(Thread.isMainThread)
                delivered.append($0)
            }
        }
        func reply(_ token: String, _ value: Int, error: String = "") throws {
            let data = try JSONSerialization.data(withJSONObject: [
                ["token": token, "error": error, "data": ["count": value]]
            ])
            store.connectionRepliesEvents.send(data)
        }
        func drain() {
            let end = Date().addingTimeInterval(3)
            while reader.busy && Date() < end {
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            precondition(!reader.busy)
        }
        read()
        read()
        precondition(sent.count == 1 && reader.busy)
        try reply(sent[0], 1)
        reader.cancel()
        read()
        precondition(sent.count == 2 && sent[0] != sent[1])
        try reply(sent[0], 2)
        try reply(sent[1], 3)
        try reply(sent[1], 4)
        drain()
        precondition(delivered == [3] && reader.error.isEmpty)
        read()
        try reply(sent[2], 5, error: "Paused")
        drain()
        precondition(delivered == [3] && reader.error == "Paused")
        read()
        try reply(sent[3], 6)
        SwellStoreLifetime.close(store)
        drain()
        read()
        precondition(sent.count == 4 && delivered == [3] && !reader.busy && reader.error.isEmpty)
    }

    @MainActor private static func testDiscoveryLibraryUpdates() {
        defer { LibraryRowTransition.clear() }
        let store = GUIStore()
        store.state.torrents = (0..<1_101).map {
            Torrent(id: $0, name: "Edition \($0)", infoHash: String($0), tags: "Linux")
        }
        let live = DiscoveryLibraryChanges(includeDetails: true)
        live.watch(store)
        let initial = DiscoveryLibraryMatches.find(store.state.torrents, query: "edition linux", previous: nil)!
        precondition(initial.identities.count == 1_101 && initial.added == 0)
        let reordered = DiscoveryLibraryMatches.find(Array(store.state.torrents.reversed()),
            query: "linux edition", previous: initial.identities)!
        precondition(reordered.added == 0 && reordered.identities == initial.identities)
        let display = TorrentSearch.inLibrary(store.state.torrents, query: "edition")
        precondition(display.count == 1_000 && display[0].belongs(in: store.state.torrents))

        var alerts = [Int]()
        let searches = DiscoverySearches(preferences: DiscoveryFixturePreferences()) { alerts.append($0) }
        let saved = DiscoveryBookmark("edition linux", source: .library)!
        searches.add(saved)
        searches.setNotifications(true, for: saved.id)
        searches.start(store)
        let probe = searches.nextProbe()!
        precondition(searches.needsLibraryScan(probe))
        searches.recordLibrary(initial, for: probe)
        func update(_ offset: Int, _ change: (inout Torrent) -> Void) {
            let old = store.state.torrents
            var next = old
            change(&next[offset])
            LibraryRowTransition.record(from: old, to: next, indices: [offset])
            store.state.torrents = next
        }
        store.state.statusText = "Unrelated change"
        update(0) { $0.progress = 0.1; $0.uploadRate = 400; $0.peerCount = 8 }
        precondition(live.version == 0 && !searches.needsLibraryScan(searches.nextProbe()!))
        update(4) { $0.state = "seeding"; $0.totalSize = 100 }
        precondition(live.version == 0 && live.detailVersion == 1 && searches.nextProbe(onlyPending: true) == nil)
        precondition(display[4].summary(in: store.state.torrents).contains("Seeding"))
        update(0) { $0.addedDate = "new"; $0.infoHash = "new" }
        precondition(live.version == 1 && !display[0].belongs(in: store.state.torrents))
        let stale = searches.nextProbe()!
        precondition(searches.needsLibraryScan(stale))
        let added = DiscoveryLibraryMatches.find(store.state.torrents, query: saved.query, previous: initial.identities)!
        precondition(added.added == 1)
        update(0) { $0.tags = "Other" }
        searches.recordLibrary(added, for: stale)
        precondition(alerts.isEmpty)
        update(0) { $0.trackerHosts = "linux.example.invalid" }
        let latest = searches.nextProbe()!
        precondition(searches.needsLibraryScan(latest))
        let fresh = DiscoveryLibraryMatches.find(store.state.torrents, query: saved.query, previous: initial.identities)!
        searches.recordLibrary(fresh, for: latest)
        precondition(alerts == [1])
        precondition(!searches.needsLibraryScan(searches.nextProbe()!))
        LibraryRowTransition.clear()
        store.state.torrents.reverse()
        precondition(live.version == 4 && searches.needsLibraryScan(searches.nextProbe(onlyPending: true)!))
        live.stop()
        searches.stop(store)
        update(0) { $0.name = "After closing" }
        precondition(live.version == 4)
        searches.start(store)
        precondition(searches.needsLibraryScan(searches.nextProbe()!))
        searches.stop(store)
    }

    private static func testDiscoveryRequests() {
        typealias Query = TorrentSearch.Query
        let first = Query(.provider, term: "alpha", address: "https://example.invalid/search")
        let read = TorrentSearch.Request(query: first)
        let replacement = TorrentSearch.Request(query: first)
        precondition(read.accepts(read, current: first, visible: true))
        precondition(!read.accepts(read, current: first, visible: false))
        precondition(!read.accepts(replacement, current: first, visible: true))
        precondition(!read.accepts(nil, current: first, visible: true))
        for changed in [Query(.folder, term: "alpha"), Query(.provider, term: "beta", address: first.address),
                        Query(.provider, term: "alpha", address: "https://other.invalid/search")] {
            precondition(!read.accepts(read, current: changed, visible: true))
        }
        let library = Query(.library, term: "alpha", address: first.address, version: 1)
        precondition(library.address.isEmpty && library != Query(.library, term: "alpha", version: 2))
        precondition(Query(.dht, term: "beta") == Query(.dht, term: "alpha"))
    }

    private static func testDiscoveryPages() {
        let alpha = DhtQuery(term: "one", order: "ranked", files: false)
        let beta = DhtQuery(term: "two", order: "ranked", files: false)
        let changed = DhtQuery(term: "one", order: "size", files: false)
        let files = DhtQuery(term: "one", order: "size", files: true)
        let a = String(repeating: "a", count: 40)
        let b = String(repeating: "b", count: 40)
        func row(_ hash: String) -> [String: Any] {
            ["infoHash": hash, "size": 20, "name": "Same title", "files": 1, "indexed": 50]
        }
        func result(_ hashes: [String], _ revision: String) -> [String: Any] {
            ["revision": revision, "results": hashes.map(row)]
        }
        var page = DhtSearchPage()
        precondition(!page.apply(["revision": "1"], requested: alpha, current: alpha))
        precondition(page.apply(result([a, b, a.uppercased(), "invalid"], "1"), requested: alpha, current: alpha))
        precondition(page.hits.map(\.id) == [a, b] && page.selection == a)
        page.selection = b
        let first = page
        precondition(!page.apply(result([a], "stale"), requested: alpha, current: beta))
        precondition(page == first && page.selected(for: beta) == nil)
        precondition(!page.apply(["revision": "2"], requested: alpha, current: alpha))
        precondition(!page.apply(result([a], "1"), requested: alpha, current: changed))
        precondition(page == first)
        precondition(page.apply(["revision": "1"], requested: alpha, current: alpha))
        precondition(page.apply(result([b, a], "2"), requested: changed, current: changed))
        precondition(page.selected(for: changed)?.id == b)
        precondition(!page.apply(result([b], "3"), requested: changed, current: files))
        precondition(page.selected(for: files) == nil)
        precondition(page.apply(result([a], "4"), requested: changed, current: changed))
        precondition(page.selected(for: changed) == nil && page.selection == nil)
        precondition(page.apply(result([a], "5"), requested: files, current: files))
        precondition(page.selected(for: files)?.id == a)
        precondition(page.apply(result([], "6"), requested: files, current: files))
        precondition(page.hits.isEmpty && page.selection == nil)
    }

    @MainActor private static func testDiscoveryTransitions(_ rows: [DhtSearchHit]) throws {
        let preferences = DiscoveryFixturePreferences()
        var alerts = [Int]()
        let searches = DiscoverySearches(preferences: preferences) { alerts.append($0) }
        let dht = DiscoveryBookmark("sample", source: .dht)!
        let library = DiscoveryBookmark("sample", source: .library)!
        let now = Date(timeIntervalSince1970: 100)
        searches.add(dht)
        searches.add(DiscoveryBookmark("sample", source: .feed(UUID()))!)
        precondition(searches.nextProbe() == nil)
        searches.setNotifications(true, for: dht.id, now: now)
        let first = searches.nextProbe()!
        searches.setNotifications(false, for: dht.id, now: now)
        searches.setNotifications(true, for: dht.id, now: now)
        searches.recordIndex(rows, for: first)
        precondition(alerts.isEmpty)
        let current = searches.nextProbe()!
        searches.recordIndex(rows + rows, for: current)
        searches.recordIndex(rows, for: current)
        precondition(alerts == [3] && searches.saved.last?.unread == 3)
        let persisted = String(decoding: preferences.records[DiscoverySearches.key]!, as: UTF8.self)
        precondition(!persisted.contains(rows[3].id) && !persisted.contains(rows[3].name))
        let restarted = DiscoverySearches(preferences: preferences) { alerts.append($0) }
        restarted.recordIndex(rows, for: restarted.nextProbe()!)
        precondition(alerts == [3] && restarted.saved.last?.unread == 3)
        let unchanged = restarted.nextProbe()!
        restarted.recordIndex(DiscoveryIndexMatches(rows, search: unchanged.search, revision: "77"), for: unchanged)
        let samePage = restarted.nextProbe()!
        precondition(samePage.revision == "77")
        let later = DhtSearchHit(["infoHash": String(repeating: "e", count: 40), "indexed": 104,
                                  "name": "Sample", "size": 20, "files": 1])!
        let pending = DiscoveryIndexMatches([later], search: samePage.search, revision: "78")
        restarted.markRead(dht.id)
        restarted.recordIndex(pending, for: samePage)
        precondition(alerts == [3, 1] && restarted.saved.last?.unread == 1)
        let beforeClear = restarted.nextProbe()!
        precondition(beforeClear.revision.isEmpty)
        restarted.clearIndexHistory(now: now)
        restarted.recordIndex(rows, for: beforeClear)
        precondition(alerts == [3, 1] && restarted.saved.last?.unread == 0)
        let beforeRemoval = restarted.nextProbe()!
        restarted.remove(dht.id)
        restarted.recordIndex(rows, for: beforeRemoval)
        precondition(alerts == [3, 1] && restarted.nextProbe() == nil)
        restarted.add(library)
        restarted.setNotifications(true, for: library.id, now: now)
        func matched(_ ids: [Int], after prior: DiscoveryLibraryMatches? = nil) -> DiscoveryLibraryMatches {
            DiscoveryLibraryMatches.find(ids.map { Torrent(id: $0, name: "sample") },
                                         query: "sample", previous: prior?.identities)!
        }
        let initial = matched([1, 2])
        restarted.recordLibrary(initial, for: restarted.nextProbe()!)
        restarted.recordLibrary(matched([2, 1], after: initial), for: restarted.nextProbe()!)
        precondition(alerts == [3, 1])
        let late = restarted.nextProbe()!
        let newer = restarted.nextProbe()!
        restarted.recordLibrary(matched([3, 4], after: initial), for: late)
        restarted.recordLibrary(matched([2, 3], after: initial), for: newer)
        precondition(alerts == [3, 1, 1])
        let stopped = restarted.nextProbe()!
        restarted.setNotifications(false, for: library.id)
        restarted.recordLibrary(matched([4], after: initial), for: stopped)
        precondition(alerts == [3, 1, 1] && restarted.nextProbe() == nil)

        let firstStore = GUIStore()
        let nextStore = GUIStore()
        restarted.start(firstStore)
        restarted.add(dht)
        restarted.setNotifications(true, for: dht.id, now: now)
        let priorStoreRead = restarted.nextProbe()!
        restarted.start(nextStore)
        restarted.recordIndex(rows, for: priorStoreRead)
        precondition(alerts == [3, 1, 1])
        let nextStoreRead = restarted.nextProbe()!
        restarted.stop(firstStore)
        restarted.recordIndex(rows, for: nextStoreRead)
        precondition(alerts == [3, 1, 1, 3])
        restarted.clearIndexHistory(now: now)
        let afterShutdown = restarted.nextProbe()!
        restarted.stop(nextStore)
        restarted.recordIndex(rows, for: afterShutdown)
        precondition(alerts == [3, 1, 1, 3])

        let original = Torrent(id: 5, name: "Library result", infoHash: String(repeating: "a", count: 40))
        var replacement = original
        let match = TorrentSearch.Match(row: original)
        replacement.progress = 0.4
        precondition(match.belongs(to: replacement))
        replacement.infoHash = String(repeating: "b", count: 40)
        precondition(!match.belongs(to: replacement))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Sample.torrent")
        try Data([1]).write(to: file)
        let fileResult = try TorrentSearch.inFolder(directory, query: "sample")[0]
        precondition(fileResult.unchangedFile())
        try Data([2, 3]).write(to: file)
        precondition(!fileResult.unchangedFile())
        try FileManager.default.removeItem(at: file)
        precondition(!fileResult.unchangedFile())
    }

    @MainActor static func testDiscovery() throws {
        func hit(_ id: String, _ indexed: Int, name: String = "Sample", size: Int = 10) -> DhtSearchHit {
            DhtSearchHit(["infoHash": String(repeating: id, count: 40), "indexed": indexed,
                          "name": name, "size": size, "files": 4,
                          "matchingFile": "Media/Title.pdf", "pathsTruncated": true,
                          "estimate": ["checked": 502, "measured": 500, "seeds": 0, "peers": 2, "replies": 1]])!
        }
        let one = hit("a", 100, name: "Edition 24.04 ARM64.iso")
        let two = hit("b", 101, name: "Edition 24.04 amd64.iso", size: 12)
        let three = hit("c", 101, name: "Road Map")
        let four = hit("d", 102, name: "road-map")
        let rows = [one, three, two, four]
        testDiscoveryPages()
        testDiscoveryRequests()
        try testDiscoveryReader()
        try testMountedDiscovery()
        testDiscoveryLayout()
        testDiscoveryLibraryUpdates()
        try testDiscoveryTransitions(rows)
        let groups = DiscoveryGroup.grouped(rows, title: \.name, size: { $0.size })
        precondition(groups.count == 2 && groups[0].rows == [one, two] && groups[1].rows == [three, four])
        precondition(!groups[0].duplicates && groups[1].duplicates)
        let strict = DiscoveryGroup.grouped(rows, enabled: false, title: \.name, size: { $0.size })
        precondition(strict.flatMap(\.rows) == rows)
        precondition(one.pathsTruncated && one.matchingFile == "Media/Title.pdf")
        let now = Date(timeIntervalSince1970: 504)
        precondition(one.estimate.missed && one.estimate.summary(now: now).contains("0 seeds"))
        precondition(one.estimate.stale(now.addingTimeInterval(3600)))
        precondition(DiscoveryEstimate([:]).summary() == "Unchecked")
        precondition(DiscoveryEstimate(["checked": 510]).summary() == "No reply")
        let contacts = DiscoveryEstimate(["checked": 500, "measured": 500, "observed": 4, "seeds": 0])
        precondition(contacts.seeders == nil && contacts.summary(now: now) == "4 contacts")
        let status = DhtIndexStatus(["checksPerMinute": 4, "metadataAttempts": 4, "metadataVerified": 3,
                                    "admitted": 4, "checks": 2, "estimates": 1, "contactsOnly": 1,
                                    "addedToday": 1, "addedWeek": 3, "canCheck": true])
        precondition(status.canCheck && status.success.contains("75") && status.addedWeek == 3)
        precondition(status.checksPerMinute == 4 && status.contactsOnly == 1)
        precondition(DhtIndexStatus().checksPerMinute == 0 && !DhtIndexStatus().canCheck)

        var bookmark = DiscoveryBookmark("  Edition  ", source: .dht, includeFiles: true)!
        let start = Date(timeIntervalSince1970: 100)
        bookmark.setNotifications(true, now: start)
        precondition(bookmark.receive([one, two]) == 1)
        precondition(bookmark.receive([three, two, one]) == 1)
        precondition(bookmark.receive([two, one, three]) == 0)
        precondition(bookmark.receive([four, two, three, one]) == 1)
        precondition(bookmark.unread == 3 && bookmark.since == 102 && bookmark.seen.count == 1)
        precondition(bookmark.seen[0].count == 64 && !bookmark.seen[0].contains(four.id))
        bookmark.setNotifications(false, now: start)
        precondition(bookmark.receive([four]) == 0 && bookmark.seen.isEmpty && bookmark.unread == 0)
        var remote = DiscoveryBookmark("Sample", source: .provider)!
        remote.setNotifications(true, now: start)
        precondition(!remote.notify && !DiscoverySource.folder.localAlerts)
        for text in ["", "  ", "https://example.invalid?q=TOKEN", "magnet:?xt=abc", "PASSKEY=123",
                     "one two three four five six seven eight nine", String(repeating: "a", count: 513)] {
            precondition(DiscoveryBookmark(text, source: .dht) == nil)
        }
        let preferences = DiscoveryFixturePreferences()
        let searches = DiscoverySearches(preferences: preferences)
        searches.add(bookmark)
        searches.add(DiscoveryBookmark("edition", source: .dht, includeFiles: true)!)
        searches.add(remote)
        searches.setNotifications(true, for: bookmark.id, now: start)
        let restored = DiscoverySearches(preferences: preferences)
        precondition(restored.saved.count == 2 && restored.saved.last?.notify == true)
        precondition(restored.saved.last?.query == "Edition" && restored.saved.last?.includeFiles == true)
        precondition(restored.saved.first?.source == .provider && restored.saved.first?.notify == false)
        restored.clearIndexHistory(now: now)
        precondition(restored.saved.last?.since == 505 && restored.saved.last?.notify == true)
        restored.remove(bookmark.id)
        restored.remove(remote.id)
        precondition(restored.saved.isEmpty && preferences.records.isEmpty)
        for i in 0...DiscoverySearches.limit { restored.add(DiscoveryBookmark("Topic \(i)", source: .library)!) }
        precondition(restored.saved.count == DiscoverySearches.limit)
        restored.showSaved()
        precondition(restored.requested)
        restored.didShow()
        precondition(!restored.requested)

        let mag = "magnet:?xt=urn:btih:" + String(repeating: "1", count: 40)
        let rss = """
            <rss version="2.0"><channel>
              <item><title>First</title><link>\(mag)</link><pubDate>Fri, 02 Jan 2026 10:00:00 +0000</pubDate>
                <seeders>80</seeders><leechers>2000</leechers></item>
              <item><title>Alias</title><link>\(mag)</link></item>
              <item><title>Second</title><link>sample.torrent</link><published>2026-01-03T11:00:00Z</published>
                <seeders>4</seeders><leechers>1</leechers></item>
              <item><title>Third</title><link>other.torrent</link><updated>2026-01-03T12:00:00.123Z</updated></item>
            </channel></rss>
            """
        let feed = try TorrentSearch.results(Data(rss.utf8), base: URL(string: "https://example.invalid/")!, localTerm: nil)
        precondition(feed.count == 3 && feed[0].item?.copies == 2 && feed[0].detail.contains("2 listings"))
        precondition(feed[0].item!.published! < feed[1].item!.published!)
        precondition(feed[1].item!.published! < feed[2].item!.published!)
        precondition(feed[1].downloadability > feed[0].downloadability && feed[2].downloadability < 0)
        let recent = TorrentSearch.Page(feed, order: .recent)
        precondition(recent.matches.map(\.title) == ["Third", "Second", "First"])
        precondition(recent.match(feed[0].id)?.title == "First" && recent.match("removed") == nil)
        let byDemand = TorrentSearch.Page(recent.source, order: .downloadability)
        precondition(byDemand.groups.map { $0.rows.first!.title } == ["Second", "First", "Third"])
        precondition(TorrentSearch.Page(byDemand.source, order: .relevance).matches.map(\.id) == feed.map(\.id))
        print("PASS: discovery cancellation, typed replies, sparse progress patches and uncapped alert identity")
        print("PASS: saved searches, local alerts, grouping, provider freshness and DHT estimates")
    }
}
