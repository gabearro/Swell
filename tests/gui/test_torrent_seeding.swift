import AppKit
import SwiftUI

extension TorrentLibraryTests {
    @MainActor static func testSeedInsights() {
        let encoded = #"""
        {"id":5,"sampled":true,"detailed":true,"accepting":true,"diskPressure":false,"writerPressure":false,
         "connected":5,"incoming":2,"connecting":1,"maxPeers":30,"knownPeers":4,"observedCopies":1,
         "interested":3,"waiting":1,"granted":2,"pending":2,"paced":1,"diskReads":8,"slotLimit":2,
         "uploadLimit":262144.0,"active":2,"recent":2,"scarce":1,"contribution":60}
        """#
        let sample = SeedReport.decode(encoded)!
        precondition(sample.copies == "1" && sample.contribution == 60)
        precondition(sample.utilization(131_072) == 0.5 && sample.utilization(1e9) == 1)
        precondition(sample.utilization(.infinity) == nil)
        precondition(sample.summary == "2 active · 1 waiting" && sample.advice.contains("bandwidth"))
        precondition(SeedReport.decode("") == nil && SeedReport.decode("{") == nil)
        func replace(_ key: String, _ replacement: Any) -> String {
            var object = try! JSONSerialization.jsonObject(with: Data(encoded.utf8)) as! [String: Any]
            object[key] = replacement
            return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }
        precondition(SeedReport.decode(replace("interested", 0)) == nil)
        precondition(SeedReport.decode(replace("observedCopies", 5)) == nil)
        precondition(SeedReport.decode(replace("sampled", false)) == nil)
        precondition(SeedReport.decode(replace("waiting", -1)) == nil)
        precondition(SeedReport.decode(replace("usableWebSeed", true)) == sample)
        precondition(SeedReport.decode(replace("usableWebSeed", false)) == sample)
        for (field, invalid) in [
            ("connected", -1), ("knownPeers", -1), ("recent", -1), ("pending", -1),
            ("incoming", 6), ("active", 6), ("waiting", 4), ("paced", 3), ("scarce", 3),
            ("diskReads", -1), ("uploadLimit", -1), ("contribution", 101)
        ] {
            precondition(SeedReport.decode(replace(field, invalid)) == nil)
        }
        precondition(SeedReport.decode(encoded + String(repeating: " ", count: 2048)) == nil)
        precondition(SeedReport.decode(replace("paced", 0))?.advice.contains("slots") == true)
        let unknown = #"""
        {"id":5,"sampled":true,"detailed":true,"accepting":false,"diskPressure":false,"writerPressure":false,
         "connected":0,"incoming":0,"connecting":0,"maxPeers":30,"knownPeers":0,"observedCopies":0,
         "interested":0,"waiting":0,"granted":0,"pending":0,"paced":0,"diskReads":0,"slotLimit":4,
         "uploadLimit":0,"active":0,"recent":0,"scarce":0,"contribution":0}
        """#
        precondition(SeedReport.decode(unknown)?.copies == "Unknown")
        precondition(SeedReport.decode(unknown)?.utilization(2048) == nil)
        precondition(SeedReport.decode(unknown)?.advice.contains("proxy") == true)
        let quiet = unknown.replacingOccurrences(of: #""connected":0"#, with: #""connected":1"#)
            .replacingOccurrences(of: #""knownPeers":0"#, with: #""knownPeers":1"#)
        precondition(SeedReport.decode(quiet)?.copies == "0")
        precondition(SeedReport.decode(quiet)?.advice.contains("No connected peer is asking") == true)
        let disk = encoded.replacingOccurrences(of: #""paced":1"#, with: #""paced":0"#)
            .replacingOccurrences(of: #""diskPressure":false"#, with: #""diskPressure":true"#)
        precondition(SeedReport.decode(disk)?.advice.contains("disk read") == true)
        let torrent = Torrent(id: 5, state: "seeding", uploaded: 5e12, seedCount: 384,
                              observedCopies: 1, uploadedToday: 2e11,
                              uploadedWeek: 3e12, seedHealthyCopies: 2, protectLastSeed: true)
        precondition(SeedReport.live(torrent, encoded)?.copies == "1")
        precondition(SeedReport.live(torrent, replace("id", 1)) == nil)
        var transition = torrent
        transition.seedProtected = true
        precondition(SeedReport.protecting(transition))
        for state in ["paused", "queued", "checking", "waiting", "error", "stopping"] {
            transition.state = state
            precondition(SeedReport.live(transition, encoded) == nil && !SeedReport.protecting(transition))
        }
        transition.state = "seeding"
        transition.pendingAction = "pause"
        precondition(SeedReport.live(transition, encoded) == nil && !SeedReport.protecting(transition))
        transition.pendingAction = ""
        transition.openingSource = true
        precondition(SeedReport.live(transition, encoded) == nil && !SeedReport.protecting(transition))
        transition.openingSource = false
        precondition(SeedReport.live(transition, encoded) == sample && SeedReport.protecting(transition))
        let details = SeedDetails(torrent: torrent, report: sample)
        let fit = NSHostingController(rootView: details).sizeThatFits(in: CGSize(width: 280, height: 1100))
        precondition(fit.width <= 280 && fit.height > 200 && fit.height < 1100)
        let legacy = SeedDetails(torrent: torrent, report: SeedReport.decode(replace("detailed", false)))
        let compact = NSHostingController(rootView: legacy).sizeThatFits(in: CGSize(width: 280, height: 1100))
        precondition(compact.width <= 280 && compact.height > 200 && compact.height < fit.height)
        let closed = NSHostingController(rootView: SeedInsightsView(torrent: torrent, encoded: encoded))
            .sizeThatFits(in: CGSize(width: 280, height: 1100))
        precondition(closed.width <= 280 && closed.height < fit.height / 2)
        print("PASS: upload diagnostics, live copies, contribution estimate and compact seeding disclosure")
    }
}
