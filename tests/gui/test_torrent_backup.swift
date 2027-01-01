import AppKit
import CryptoKit
import Foundation

extension TorrentLibraryTests {
    @MainActor static func testLibraryBackup() throws {
        let files = FileManager.default
        let box = files.temporaryDirectory.appendingPathComponent("swell-backup-" + UUID().uuidString)
        let suite = "SwellBackupFixture." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? files.removeItem(at: box)
        }
        let support = box.appendingPathComponent("OldHome/Support")
        let home = support.deletingLastPathComponent()
        let restored = box.appendingPathComponent("NewHome/Support")
        try files.createDirectory(at: support.appendingPathComponent("Metadata"), withIntermediateDirectories: true)
        try files.createDirectory(at: support.appendingPathComponent("Resume"), withIntermediateDirectories: true)
        let controls = TorrentLibraryControls(defaults: defaults)
        controls.compactRows = true
        controls.tableLayout = true
        controls.sort(by: .ratio, reversed: true)
        controls.setRules([LibraryRule(label: "Research", field: .name, pattern: "study")])
        var collection = SmartCollection(name: "Quiet files")
        collection.traffic = .quiet
        controls.setSmartCollections([collection])
        defaults.set(true, forKey: SearchDefaults.filesKey)
        defaults.set(false, forKey: SearchDefaults.groupKey)
        precondition(SwellVideoPlayer.selected(in: defaults) == .system)
        defaults.set("removed-player", forKey: SwellVideoPlayer.key)
        precondition(SwellVideoPlayer.selected(in: defaults) == .system)
        defaults.set(SwellVideoPlayer.swell.rawValue, forKey: SwellVideoPlayer.key)
        defaults.set("excluded secret", forKey: "unrelated")
        let preferences = try JSONEncoder().encode(BackupViewSettings(defaults: defaults))
        precondition(preferences.range(of: Data("excluded secret".utf8)) == nil)

        func hex(_ bytes: some Sequence<UInt8>) -> String {
            bytes.map { String(format: "%02x", $0) }.joined()
        }
        let info = "d6:lengthi8e4:name4:test12:piece lengthi4e6:pieces40:xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxe"
        let raw = Data(info.utf8)
        let key = hex(Insecure.SHA1.hash(data: raw))
        let tracker = "https://example.invalid/announce/private-passkey"
        let data = Data("d8:announce\(tracker.utf8.count):\(tracker)4:info\(info)e".utf8)
        let source = home.appendingPathComponent("original.torrent")
        try data.write(to: source)
        let cached = Data(info.replacingOccurrences(of: "test", with: "seed").utf8)
        let hash = hex(Insecure.SHA1.hash(data: cached))
        try cached.write(to: support.appendingPathComponent("Metadata/\(hash).info"))
        let publicInfo = Data(info.replacingOccurrences(of: "test", with: "open").utf8)
        let publicHash = hex(Insecure.SHA1.hash(data: publicInfo))
        let exact = "https://example.invalid/open.torrent"
        let publicTracker = "https://example.invalid/announce"
        let sourceID = hex(SHA256.hash(data: Data(exact.utf8)))
        let hints = Data(("d4:hash40:\(publicHash)5:seedsle6:source64:\(sourceID)" +
                          "8:trackersll\(publicTracker.utf8.count):\(publicTracker)eee").utf8)
        try publicInfo.write(to: support.appendingPathComponent("Metadata/\(publicHash).info"))
        try hints.write(to: support.appendingPathComponent("Metadata/\(publicHash).sources"))
        let magnet = "magnet:?xt=urn:btih:\(hash)&so=0&tr=https%3A%2F%2Fexample.invalid%2Fprivate"
        let payload = Data(repeating: 0x41, count: 2 << 20)
        let destination = home.appendingPathComponent("Downloads")
        try files.createDirectory(at: destination, withIntermediateDirectories: true)
        try payload.write(to: destination.appendingPathComponent("test"))
        try payload.write(to: support.appendingPathComponent("Resume/\(hash).resume"))
        try payload.write(to: support.appendingPathComponent("Metadata/unreferenced.info"))
        let settings: [String: Any] = [
            "downloadDir": destination.path,
            "completedDir": "/Volumes/Archive/Done", "completedVolumeId": "known",
            "network": ["proxyPassword": "never saved", "proxyUsername": "test",
                        "blocklistPath": home.appendingPathComponent("Local/IP ranges").path]
        ]
        let row: [String: Any] = ["path": source.path, "downloadDir": destination.path,
                                  "filePriorities": ["high"], "verifiedSnapshot": "AQ==",
                                  "infoHash": key, "downloaded": 4, "uploaded": 9_000_000_001]
        let rows: [[String: Any]] = [
            row, ["magnetUri": magnet, "infoHash": hash, "path": "", "private": true],
            ["magnetUri": "magnet:?xt=urn:btih:" + String(repeating: "f", count: 40),
             "infoHash": String(repeating: "f", count: 40), "path": ""],
            ["magnetUri": "magnet:?xt=urn:btih:\(publicHash)&xs=\(exact)", "infoHash": publicHash, "path": ""]
        ]
        let library = try JSONSerialization.data(withJSONObject: ["settings": settings, "torrents": rows])
        let archive = box.appendingPathComponent("library.swellbackup")
        let phrase = "étude de sauvegarde 2026"
        let count = try BackupArchive.export(session: library, preferences: preferences, root: support,
                                             home: home.path, to: archive, phrase: phrase)
        precondition(count == 4)
        let encrypted = try Data(contentsOf: archive)
        precondition(encrypted.count < 8192)
        for text in [tracker, hash, magnet, "verifiedSnapshot", "Research", "Quiet files", phrase, source.path] {
            precondition(encrypted.range(of: Data(text.utf8)) == nil)
        }
        let mode = try files.attributesOfItem(atPath: archive.path)[.posixPermissions] as? NSNumber
        precondition(mode?.intValue == 0o600)
        let stage = try BackupArchive.stage(archive, phrase: phrase.decomposedStringWithCanonicalMapping,
                                            root: restored, previous: Data("{}".utf8))
        precondition(stage.count == 4)
        let folder = stage.folder
        let mapped = try BackupArchive.read(folder.appendingPathComponent("session.json"))
        let decoded = try JSONSerialization.jsonObject(with: mapped) as! [String: Any]
        let newRows = decoded["torrents"] as! [[String: Any]]
        let options = decoded["settings"] as! [String: Any]
        let network = options["network"] as! [String: Any]
        precondition(options["downloadDir"] as? String == "~/Downloads")
        precondition(options["completedDir"] as? String == "/Volumes/Archive/Done")
        precondition(options["completedVolumeId"] as? String == "known")
        precondition(network["proxyPassword"] == nil && network["proxyUsername"] as? String == "test")
        precondition(network["blocklistPath"] as? String == "~/Local/IP ranges")
        precondition(newRows[0]["path"] as? String == "0.torrent")
        precondition(newRows[0]["downloadDir"] as? String == "~/Downloads")
        precondition(newRows[0]["filePriorities"] as? [String] == ["high"])
        precondition(newRows[0]["verifiedSnapshot"] as? String == "AQ==")
        precondition(newRows[0]["uploaded"] as? Int == 9_000_000_001)
        precondition(newRows[1]["magnetUri"] as? String == magnet && newRows[1]["private"] as? Bool == true)
        precondition(newRows[1]["backupInfo"] as? Bool == true && newRows[2]["backupInfo"] as? Bool == false)
        let original = try Data(contentsOf: folder.appendingPathComponent("0.torrent"))
        let stored = try Data(contentsOf: folder.appendingPathComponent("Metadata/\(hash).info"))
        precondition(original == data && stored == cached)
        let stageMarker = try BackupArchive.read(folder.appendingPathComponent(".restore-stage"))
        precondition(stageMarker == Data(stage.token.utf8))
        precondition(!files.fileExists(atPath: folder.appendingPathComponent("Resume").path))
        let metadata = try files.contentsOfDirectory(atPath: folder.appendingPathComponent("Metadata").path)
        precondition(Set(metadata) == ["\(hash).info", "\(publicHash).info", "\(publicHash).sources"])
        let publicHints = try BackupArchive.read(folder.appendingPathComponent("Metadata/\(publicHash).sources"))
        precondition(publicHints == hints && newRows[3]["backupSources"] as? Bool == true)
        let restoredControls = TorrentLibraryControls()
        let saved = try BackupArchive.read(folder.appendingPathComponent("preferences.json"))
        defaults.removeObject(forKey: SearchDefaults.filesKey)
        defaults.removeObject(forKey: SearchDefaults.groupKey)
        defaults.removeObject(forKey: SwellVideoPlayer.key)
        var oldPreferences = try JSONSerialization.jsonObject(with: saved) as! [String: Any]
        oldPreferences.removeValue(forKey: "search")
        oldPreferences.removeValue(forKey: "videoPlayer")
        let legacy = try JSONDecoder().decode(BackupViewSettings.self, from: JSONSerialization.data(withJSONObject: oldPreferences))
        try legacy.apply(to: restoredControls, defaults: defaults)
        precondition(SwellVideoPlayer.selected(in: defaults) == .system)
        precondition(!SearchDefaults(defaults).includeFiles && SearchDefaults(defaults).grouped)
        try JSONDecoder().decode(BackupViewSettings.self, from: saved).apply(to: restoredControls, defaults: defaults)
        precondition(SwellVideoPlayer.selected(in: defaults) == .swell)
        precondition(SearchDefaults(defaults).includeFiles && !SearchDefaults(defaults).grouped)
        precondition(restoredControls.compactRows && restoredControls.tableLayout)
        precondition(restoredControls.order == .ratio && restoredControls.reversed)
        precondition(restoredControls.rules == controls.rules && restoredControls.smartCollections == [collection])
        print("PASS: encrypted library, portable sources, home paths, drive identity, groups and smart collections")

        func invalid(_ bytes: Data, password: String = "étude de sauvegarde 2026") throws {
            let path = box.appendingPathComponent("invalid.swellbackup")
            try bytes.write(to: path)
            do {
                _ = try BackupArchive.stage(path, phrase: password, root: restored, previous: preferences)
                preconditionFailure("Accepted an invalid archive")
            } catch { }
            let kept = try files.contentsOfDirectory(atPath: restored.path)
            precondition(kept == [folder.lastPathComponent])
        }
        try invalid(encrypted, password: "wrong passphrase")
        var edited = encrypted
        edited[edited.count - 2] ^= 0x20
        try invalid(edited)
        for importing in [false, true] {
            let progress = Progress(totalUnitCount: -1)
            let observer = progress.observe(\.completedUnitCount, options: [.new]) { item, _ in
                if item.completedUnitCount == 1 { item.cancel() }
            }
            defer { observer.invalidate() }
            let cancelled = box.appendingPathComponent("cancelled.swellbackup")
            do {
                if importing {
                    _ = try BackupArchive.stage(archive, phrase: phrase, root: restored,
                                                previous: preferences, progress: progress)
                } else {
                    try BackupArchive.export(session: library, preferences: preferences, root: support,
                                             home: home.path, to: cancelled, phrase: phrase, progress: progress)
                }
                preconditionFailure("Cancelled operation published data")
            } catch is CancellationError { }
            precondition(!files.fileExists(atPath: cancelled.path))
            let entries = try files.contentsOfDirectory(atPath: restored.path)
            precondition(entries == [folder.lastPathComponent])
        }
        let recovery = folder.appendingPathComponent("Previous session.json")
        try Data("keep".utf8).write(to: recovery)
        let abandoned = try BackupArchive.stage(archive, phrase: phrase, root: restored, previous: preferences)
        let old = restored.appendingPathComponent(".backup-" + BackupArchive.token() + ".json")
        try Data("stale".utf8).write(to: old)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: old.path)
        let alias = restored.appendingPathComponent(".backup-" + BackupArchive.token() + ".json")
        try files.createSymbolicLink(at: alias, withDestinationURL: recovery)
        BackupArchive.retireAbandonedWork(in: restored)
        precondition(files.fileExists(atPath: old.path) && files.fileExists(atPath: abandoned.folder.path))
        let later = Date().addingTimeInterval(172_800)
        let pending = restored.appendingPathComponent(".restore-request")
        try Data(abandoned.token.utf8).write(to: pending)
        BackupArchive.retireAbandonedWork(in: restored, now: later)
        precondition(files.fileExists(atPath: abandoned.folder.path))
        try files.removeItem(at: pending)
        BackupArchive.retireAbandonedWork(in: restored, now: later)
        precondition(!files.fileExists(atPath: abandoned.folder.path) && !files.fileExists(atPath: old.path))
        precondition(files.fileExists(atPath: recovery.path) && files.fileExists(atPath: alias.path))
        precondition(files.fileExists(atPath: folder.appendingPathComponent("0.torrent").path))
        try files.removeItem(at: alias)
        print("PASS: cancellation cleans temporary work, stale cleanup preserves active requests and recovery data")
        try invalid(encrypted.dropLast())
        try invalid(encrypted + Data([0]))
        try invalid(Data("unknown version".utf8))
        edited = encrypted
        edited.replaceSubrange(24..<28, with: [255, 255, 255, 255])
        try invalid(edited)
        func refused(_ archiveURL: URL, model: Data = Data()) {
            do {
                _ = try BackupArchive.export(session: model.isEmpty ? library : model, preferences: preferences,
                                             root: support, home: home.path, to: archiveURL, phrase: phrase)
                preconditionFailure("Unsafe backup export")
            } catch { }
        }
        refused(archive)
        let unchanged = try Data(contentsOf: archive)
        precondition(unchanged == encrypted)
        // A single record crosses several read boundaries on external media.
        // The extra top-level comment is metadata outside the info hash.
        let large = Data("d7:comment\(payload.count):".utf8) + payload + Data("4:info\(info)e".utf8)
        try large.write(to: source)
        let largeArchive = box.appendingPathComponent("large.swellbackup")
        try BackupArchive.export(session: library, preferences: preferences, root: support,
                                 home: home.path, to: largeArchive, phrase: phrase)
        let largeStage = try BackupArchive.stage(largeArchive, phrase: phrase, root: restored, previous: preferences)
        let largeCopy = try BackupArchive.read(largeStage.folder.appendingPathComponent("0.torrent"))
        precondition(largeCopy == large)
        let rejected = box.appendingPathComponent("rejected.swellbackup")
        try cached.write(to: source)
        refused(rejected)
        try files.removeItem(at: source)
        try files.createSymbolicLink(at: source, withDestinationURL: archive)
        refused(rejected)
        var malicious = rows[1]
        malicious["infoHash"] = "../../outside"
        refused(rejected, model: try JSONSerialization.data(withJSONObject: ["settings": settings, "torrents": [malicious]]))
        precondition(!files.fileExists(atPath: rejected.path))
        let allFiles = try files.contentsOfDirectory(atPath: box.path)
        precondition(!allFiles.contains { $0.hasPrefix(".swell-") })
        print("PASS: wrong key, corruption, trailing bytes, oversize, symlink and overwrite refusal")
    }
}
