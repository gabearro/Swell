import Foundation
import CryptoKit

extension TorrentLibraryTests {
    @MainActor static func testComposer() throws {
        try testFileSelection()
        let drafts = GUIStore()
        drafts.state.downloadDir = "/Downloads"
        drafts.state.addDownloadDir = "/Downloads/./"
        precondition(CompletionFolders(drafts.state, readOnly: false) == nil)
        drafts.state.incompleteDir = "/Incoming"
        precondition(CompletionFolders(drafts.state, readOnly: false)?.completed == "/Downloads")
        drafts.state.completedDir = "/Finished"
        let route = CompletionFolders(drafts.state, readOnly: false)
        precondition(route?.working == "/Incoming" && route?.completed == "/Finished")
        precondition(CompletionFolders(drafts.state, readOnly: true) == nil)
        drafts.state.incompleteDir = ""
        precondition(CompletionFolders(drafts.state, readOnly: false)?.working == "/Downloads")
        drafts.state.addDownloadDir = "/Elsewhere"
        precondition(CompletionFolders(drafts.state, readOnly: false) == nil)
        testPreviewLifecycle()
        try testAutomaticSwarmPreview()
        try testCreatedSeed()
        try testTorrentCreation()
        precondition(TorrentCreator().format == .v1)
        try testModernCreation()
        let destination = "/Volumes/Fixture SSD/Torrents"
        let absent = ComposerVolume.check(destination) { _ in nil }
        precondition(absent == .missing("Fixture SSD"))
        let mounted = ComposerVolume.check(destination) { mount in
            precondition(mount == "/Volumes/Fixture SSD")
            return TorrentDrive.Capacity(uuid: "", name: "Fixture SSD", free: 500, total: 1024)
        }
        precondition(mounted == .available(500))
        print("PASS: file tree, priorities, shared pieces, read-only seeding and v1, hybrid and v2 creation")
    }

    @MainActor private static func testCreatedSeed() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("seed-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let folder = root.appendingPathComponent("Original Files", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("payload.bin")
        try Data("fixture".utf8).write(to: file)
        // A one-file folder still needs the folder layout. The single file
        // must be opened at parent/name, never at parent/name/name.
        for (input, mode) in [(file, "file"), (folder, "folder")] {
            let source = try TorrentCreation.inspect(input)
            let saved = root.appendingPathComponent("\(mode).torrent")
            try TorrentCreation.create(from: source, at: saved, pieceSize: 16_384,
                                       trackers: "", isPrivate: false, progress: { _ in })
            let created = ComposerSeed(source: source, saved: saved)!
            precondition(ComposerSeed(source: nil, saved: saved) == nil)
            precondition(ComposerSeed(source: source, saved: nil) == nil)
            precondition(created.parent == input.deletingLastPathComponent().path)
            let store = GUIStore()
            var modes: [String] = []
            var choices: [String] = []
            var submittedFolders: [String] = []
            let review = ComposerReview { store, action in
                switch action {
                case .previewTorrent, .cancelPreview:
                    precondition(store.state.addSeedSource.isEmpty)
                case .addTorrentFromFile:
                    modes.append(store.state.addSeedSource)
                    choices.append(store.state.addFilePriorities)
                    submittedFolders.append(store.state.addDownloadDir)
                    store.state.addError = "Already in library"
                default: preconditionFailure("Unexpected seed command")
                }
            }
            store.state.downloadDir = created.parent
            store.state.addDownloadDir = store.state.downloadDir
            store.state.addTorrentPath = saved.path
            store.state.addSeedSource = "stale"
            review.changeSource(saved.path, in: store, refresh: true, created: created)
            precondition(review.pending && !review.canSubmit(store.state))
            let model = try ComposerFiles(json: """
                {"name":"\(input.lastPathComponent)","infoHash":"01","pieceLength":16,
                 "files":[{"path":"payload.bin","length":7,"padLength":9}]}
                """)
            review.finishPreview(model, message: "")
            precondition(model.payloadBytes == 7)
            // A matching default must protect the originals without a click.
            precondition(created.mode(in: store.state) == mode)
            // Return to Create, begin a different source, then return to
            // the first draft. No mutable creator state accompanies submit.
            review.cancel(in: store)
            let second = TorrentCreator()
            second.inspect(input == file ? folder : file)
            second.cancel()
            precondition(second.saved == nil && review.created?.mode(in: store.state) == mode)
            review.submit(in: store)
            precondition(modes == [mode] && store.state.addSeedSource.isEmpty)
            review.apply("skip")
            store.state.addDownloadDir = created.parent + "/nested/.././"
            review.destinationChanged(in: store)
            precondition(store.state.addError.isEmpty)
            precondition(review.canSubmit(store.state))
            review.submit(in: store)
            precondition(modes == [mode, mode] && choices == ["", ""])
            // Changing the destination restores ordinary download selection.
            store.state.addDownloadDir = created.parent + "-copy"
            store.state.addSeedSource = mode
            review.destinationChanged(in: store)
            precondition(store.state.addSeedSource.isEmpty && created.mode(in: store.state) == nil)
            precondition(!review.canSubmit(store.state))
            review.apply("high")
            review.submit(in: store)
            precondition(modes.last == "" && choices.last == #"["high"]"#)
            precondition(store.state.addFilePriorities.isEmpty && store.state.addSeedSource.isEmpty)
            store.state.addDownloadDir = created.parent
            review.submit(in: store)
            precondition(modes.last == mode && choices.last == "" && store.state.addSeedSource.isEmpty)
            // The input folder can match the automatic staging directory
            // while a different default is displayed in the Add sheet.
            store.state.downloadDir = created.parent + "-default"
            store.state.addDownloadDir = store.state.downloadDir
            store.state.incompleteDir = created.parent
            precondition(created.mode(in: store.state) == mode)
            review.submit(in: store)
            precondition(modes.last == mode && submittedFolders.last == created.parent)
            precondition(store.state.addDownloadDir == store.state.downloadDir)
            store.state.addTorrentPath = root.path + "/./" + saved.lastPathComponent
            precondition(created.mode(in: store.state) == mode)
            store.state.addTorrentPath = root.appendingPathComponent("other.torrent").path
            precondition(created.mode(in: store.state) == nil)
            precondition(!review.canSubmit(store.state))
            review.changeSource(store.state.addTorrentPath, in: store)
            precondition(review.created == nil)
            review.finishPreview(model, message: "")
            review.submit(in: store)
            precondition(modes == [mode, mode, "", mode, mode, ""])
            store.state.addTorrentPath = ""
            precondition(created.mode(in: store.state) == nil)
        }
    }

    @MainActor private static func testPreviewLifecycle() {
        // Record commands in memory. These tests never load the bridge.
        let store = GUIStore()
        var commands: [String] = []
        let review = ComposerReview { _, action in
            switch action {
            case .previewTorrent: commands.append("preview")
            case .cancelPreview: commands.append("cancel")
            case .addTorrentFromMagnet: commands.append("add")
            default: preconditionFailure("Unexpected preview command")
            }
        }
        let first = "magnet:?xt=urn:btih:" + String(repeating: "a", count: 40)
        let second = "magnet:?xt=urn:btih:" + String(repeating: "b", count: 40)
        store.state.addMagnetLink = "\u{00a0}\(first)\n"
        review.changeSource(ComposerReview.input(store.state), in: store)
        precondition(commands.isEmpty && review.canSubmit(store.state))
        review.request(in: store)
        review.request(in: store)
        precondition(commands == ["preview"] && store.state.addMagnetLink == first)
        precondition(review.pending && review.canSubmit(store.state))
        store.state.addMagnetLink = second
        review.changeSource(second, in: store)
        review.request(in: store)
        store.state.addPreviewSource = first
        store.state.addPreviewError = "Stale request"
        review.acceptResponse(in: store)
        precondition(review.error.isEmpty && review.pending)
        store.state.addPreviewSource = second
        store.state.addPreviewError = "Peers unavailable"
        review.acceptResponse(in: store)
        precondition(review.error == "Peers unavailable" && review.canSubmit(store.state))
        review.request(in: store)
        store.state.addPreviewSource = second
        store.state.addPreviewJSON = #"{"name":"x","infoHash":"01","files":[{"path":"a","length":1}]}"#
        review.acceptResponse(in: store)
        review.stop(in: store)
        review.cancel(in: store)
        precondition(review.canSubmit(store.state) && store.state.addPreviewJSON.isEmpty)
        review.submit(in: store)
        precondition(commands == ["preview", "cancel", "preview", "preview", "cancel", "add"])
        store.state.addTorrentPath = "/fixture.torrent"
        review.changeSource(store.state.addTorrentPath, in: store)
        review.stop(in: store)
        precondition(!review.error.isEmpty && !review.canSubmit(store.state))
        review.request(in: store)
        precondition(review.pending && review.error.isEmpty)
        review.cancel(in: store)
    }

    @MainActor private static func testAutomaticSwarmPreview() throws {
        let store = GUIStore()
        var previews = [String]()
        var cancellations = 0
        let review = ComposerReview { store, action in
            switch action {
            case .previewTorrent: previews.append(store.state.addMagnetLink)
            case .cancelPreview: cancellations += 1
            case .addTorrentFromMagnet: break
            default: preconditionFailure("Unexpected automatic preview action")
            }
        }
        func input(_ text: String) {
            store.state.addMagnetLink = text
            review.changeSource(ComposerReview.input(store.state), in: store)
        }
        func run(until done: () -> Bool, for timeout: TimeInterval = 2) {
            let deadline = Date().addingTimeInterval(timeout)
            while !done(), Date() < deadline {
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
        }
        let first = "magnet:?xt=urn:btih:" + String(repeating: "a", count: 40)
        let last = "magnet:?dn=X&xt=urn%3Abtmh%3A1220" + String(repeating: "f", count: 64)
        input(String(first.dropLast()))
        run(until: { !previews.isEmpty }, for: 0.4)
        precondition(previews.isEmpty && !review.pending)
        input(first)
        input(last)
        run(until: { review.pending })
        precondition(previews == [last] && review.pending && review.canSubmit(store.state))
        store.state.addPreviewSource = first
        store.state.addSwarmJSON = #"{"state":"private"}"#
        review.acceptResponse(in: store)
        precondition(review.swarm == nil)
        store.state.addPreviewSource = last
        store.state.addSwarmJSON = #"{"state":"checking","trackerReplies":2,"trackerSeeds":12,"trackerPeers":7}"#
        store.state.addPreviewJSON = #"{"name":"x","infoHash":"01","files":[{"path":"a","length":1}]}"#
        review.acceptResponse(in: store)
        run(until: { !review.pending })
        precondition(review.files?.name == "x" && review.swarm?.best?.total == 19)
        review.apply("skip")
        precondition(!review.canSubmit(store.state))
        store.state.addPreviewSource = last
        store.state.addSwarmJSON = #"{"state":"finished","trackerReplies":2,"trackerSeeds":12,"trackerPeers":7,"dhtReplies":3,"dhtSeeds":8,"dhtPeers":18}"#
        review.acceptResponse(in: store)
        precondition(review.swarm?.best?.total == 26 && review.swarm?.best?.seeds == 8)
        precondition(review.swarm?.explanation.contains("Tracker") == true)
        precondition(review.files?.selectedCount == 0 && !review.canSubmit(store.state))
        input(first)
        precondition(review.swarm == nil)
        review.cancel(in: store)
        input(last)
        review.submit(in: store)
        run(until: { previews.count > 1 }, for: 0.4)
        precondition(previews == [last] && cancellations == 0)

        func swarm(_ json: String) throws -> ComposerSwarm {
            try JSONDecoder().decode(ComposerSwarm.self, from: Data(json.utf8))
        }
        let zero = try swarm(#"{"state":"finished","trackerReplies":1,"trackerSeeds":0,"trackerPeers":0}"#)
        let missing = try swarm(#"{"state":"finished","trackerReplies":0,"trackerSeeds":0,"trackerPeers":0}"#)
        let fallback = try swarm(#"{"state":"finished","observed":5}"#)
        let invalid = try swarm(#"{"state":"finished","dhtReplies":1,"dhtSeeds":-1,"dhtPeers":7}"#)
        let hidden = try swarm(#"{"state":"private","dhtReplies":1,"dhtSeeds":2,"dhtPeers":7}"#)
        precondition(zero.best?.total == 0 && zero.summary != missing.summary)
        precondition(missing.best == nil && fallback.summary.contains("At least 5"))
        precondition(invalid.best == nil && hidden.best == nil && hidden.summary.contains("Private"))
        print("PASS: automatic magnet preview, cancellation, private and empty swarms, overlap and late replies")
    }

    private static func testFileSelection() throws {
        // Two separate folders are intentionally interleaved in metainfo order.
        var model = try ComposerFiles(json: """
            {"name":"Fixture","infoHash":"abc","pieceLength":8,"files":[
              {"path":"A/one","length":3},
              {"path":"B/two","length":3,"priority":"high"},
              {"path":"A/deep/three","length":3},
              {"path":"last","length":2,"priority":"skip"}]}
            """)
        precondition(model.selectedCount == 3 && model.selectedBytes == 9 && model.requiredBytes == 11)
        let unchanged = try model.encodedPriorities()
        precondition(unchanged.isEmpty)
        let folder = model.visible[0]
        precondition(model.nodes[folder].name == "A" && model.nodes[folder].count == 2)
        precondition(model.nodes[folder].checked && model.nodes[folder].bytes == 6)
        precondition(model.commonPriority == nil && model.nodes[folder].priority == "normal")
        model.toggle(folder)
        precondition(model.visible.count == 4)
        model.filter(" DEEP/tHree ")
        precondition(model.visible.count == 1 && model.nodes[model.visible[0]].file == 2)
        model.apply("skip", to: model.visible[0])
        precondition(!model.nodes[folder].checked && model.nodes[folder].selected == 1)
        precondition(model.nodes[folder].priority == nil && model.nodes[model.visible[0]].priority == "skip")
        precondition(model.requiredBytes == 8 && model.selectedBytes == 6)
        model.filter("")
        model.apply("skip", to: folder)
        precondition(model.selectedBytes == 3 && model.requiredBytes == 8)
        model.apply("sequential", to: folder)
        let choices = try JSONDecoder().decode([String].self, from: Data(model.encodedPriorities().utf8))
        precondition(choices == ["sequential", "high", "sequential", "skip"])
        model.apply("stream", to: folder)
        precondition(model.nodes[folder].priority == "stream" && model.commonPriority == nil)
        let streams = try JSONDecoder().decode([String].self, from: Data(model.encodedPriorities().utf8))
        precondition(streams == ["stream", "high", "stream", "skip"])
        model.apply("skip")
        precondition(model.selectedCount == 0 && model.selectedBytes == 0 && model.requiredBytes == 0)
        precondition(model.commonPriority == "skip" && model.nodes[folder].priority == "skip")
        model.apply("high", to: model.visible.last!)
        precondition(model.selectedBytes == 2 && model.requiredBytes == 3)
        model.apply("normal")
        precondition(model.selectedCount == 4 && model.selectedBytes == 11 && model.requiredBytes == 11)
        precondition(model.commonPriority == "normal")
        model.apply("high", to: folder)
        model.filter("three")
        model.setSelected(false, to: model.visible[0])
        model.setSelected(true, to: folder)
        precondition(model.priorities == ["high", "normal", "high", "normal"])
        precondition(model.commonPriority == nil && model.nodes[folder].priority == "high")
        model.apply("sequential", to: model.visible[0])
        model.apply("skip")
        model.setSelected(true)
        precondition(model.priorities == ["high", "normal", "sequential", "normal"])
        precondition(model.commonPriority == nil && model.nodes[folder].priority == nil)

        var padded = try ComposerFiles(json: """
            {"name":"Fixture","infoHash":"abc","pieceLength":8,"files":[
              {"path":"a","length":3,"padLength":5,"priority":"skip"},
              {"path":"b","length":7}]}
            """)
        precondition(padded.selectedBytes == 7 && padded.requiredBytes == 7)
        padded.apply("normal")
        precondition(padded.selectedBytes == 10 && padded.requiredBytes == 10)

        // The first shared piece has 6 payload bytes and 2 virtual bytes.
        // The next two full pieces both overlap the selected long file.
        var mixed = try ComposerFiles(json: """
            {"name":"Fixture","infoHash":"abc","pieceLength":8,"files":[
              {"path":"a","length":3,"priority":"skip"},
              {"path":"b","length":3,"padLength":2},
              {"path":"c","length":2,"priority":"skip"},
              {"path":"d","length":11},
              {"path":"e","length":3,"priority":"skip"},
              {"path":"f","length":2,"priority":"skip"}]}
            """)
        precondition(mixed.selectedBytes == 14 && mixed.requiredBytes == 22)
        mixed.setSelected(true, to: mixed.visible[0])
        precondition(mixed.selectedBytes == 17 && mixed.requiredBytes == 22)
        mixed.setSelected(false, to: mixed.visible[3])
        precondition(mixed.selectedBytes == 6 && mixed.requiredBytes == 6)
        mixed.setSelected(true, to: mixed.visible[4])
        precondition(mixed.selectedBytes == 9 && mixed.requiredBytes == 14)
        mixed.setSelected(true)
        precondition(mixed.selectedBytes == 24 && mixed.requiredBytes == 24)
        for entries in ["", #"{"path":"bad","length":-1}"#,
                        #"{"path":"a","length":3},{"path":"a","length":2}"#,
                        #"{"path":"a/n","length":3},{"path":"a","length":2}"#,
                        #"{"path":"a","length":3},{"path":"a/n","length":2}"#,
                        #"{"path":"a//b","length":1}"#,
                        #"{"path":"huge","length":9223372036854775807,"padLength":1}"#] {
            let input = #"{"name":"bad","infoHash":"abc","files":[\#(entries)]}"#
            precondition((try? ComposerFiles(json: input)) == nil)
        }
    }

    private static func testTorrentCreation() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("composer-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let folder = root.appendingPathComponent("bundle")
        let nested = folder.appendingPathComponent("猫")
        try manager.createDirectory(at: nested, withIntermediateDirectories: true)
        precondition((try? TorrentCreation.inspect(folder)) == nil)
        let target = root.appendingPathComponent("fixture.torrent")
        let partA = folder.appendingPathComponent("a.bin")
        let partB = nested.appendingPathComponent("b.bin")
        let a = Data(repeating: 0x31, count: 16_380)
        let b = Data(repeating: 0x82, count: 23)
        try b.write(to: partB)
        try a.write(to: partA)
        try Data().write(to: folder.appendingPathComponent("empty"))
        try b.write(to: folder.appendingPathComponent(".hidden"))
        let link = folder.appendingPathComponent("link")
        try manager.createSymbolicLink(at: link, withDestinationURL: partB)
        precondition((try? TorrentCreation.inspect(link)) == nil)

        let source = try TorrentCreation.inspect(folder)
        precondition(source.parent.path == folder.deletingLastPathComponent().path)
        precondition(source.directory && source.bytes == a.count + b.count)
        precondition(source.files.map(\.path) == ["a.bin", "empty", "猫/b.bin"])
        precondition(source.automaticPieceSize == 16_384 && source.count(for: 16_384) == 2)
        let first = "https://tracker.invalid/a"
        let second = "udp://tracker.invalid:80/announce"
        let trackers = " \(first) \n\n\(second)\n\(first)"
        let parsed = try TorrentCreation.trackers(trackers, isPrivate: true)
        precondition(parsed == [first, second])
        for bad in ["", "http://", "ftp://example.invalid", "udp://example.invalid",
                    "udp://example.invalid:99999", "https://example.invalid/a b"] {
            precondition((try? TorrentCreation.trackers(bad, isPrivate: true)) == nil)
        }

        func write(_ source: TorrentCreation.Source, to url: URL, size: Int = 16_384) throws {
            try TorrentCreation.create(from: source, at: url, pieceSize: size, trackers: trackers,
                                       isPrivate: true, progress: { _ in })
        }
        try write(source, to: target)
        let output = try Data(contentsOf: target)
        let stream = a + b
        func field(_ string: String) -> String { "\(string.utf8.count):\(string)" }
        let header = [
            "d8:announce\(field(first))13:announce-listll\(field(first))el\(field(second))ee",
            "10:created by5:Swell4:infod5:filesl",
            "d6:lengthi16380e4:pathl5:a.binee",
            "d6:lengthi0e4:pathl5:emptyee",
            "d6:lengthi23e4:pathl3:猫5:b.bineee",
            "4:name6:bundle12:piece lengthi16384e6:pieces40:"].joined()
        var expected = Data(header.utf8)
        expected.append(contentsOf: Insecure.SHA1.hash(data: stream.prefix(16_384)))
        expected.append(contentsOf: Insecure.SHA1.hash(data: stream.dropFirst(16_384)))
        expected.append(contentsOf: "7:privatei1eee".utf8)
        precondition(output == expected)

        // Never overwrite part of the input or an existing output on error.
        precondition((try? write(source, to: partA)) == nil)
        precondition((try? write(source, to: target, size: 77)) == nil)
        try b.write(to: partA)
        precondition((try? write(source, to: target)) == nil)
        let unchanged = try Data(contentsOf: target)
        precondition(unchanged == output)

        // An exact multiple of the piece size must not get a final empty hash.
        let single = root.appendingPathComponent("single")
        let payload = Data(repeating: 0x5C, count: 2 << 20)
        try payload.write(to: single)
        let file = try TorrentCreation.inspect(single)
        precondition(file.parent.path == single.deletingLastPathComponent().path)
        precondition(!file.directory && file.count(for: 2 << 20) == 1)
        try TorrentCreation.create(from: file, at: target, pieceSize: 2 << 20,
                                   trackers: "", isPrivate: false, progress: { _ in })
        let actual = try Data(contentsOf: target)
        var one = Data(("d10:created by5:Swell4:infod6:lengthi2097152e" +
                        "4:name6:single12:piece lengthi2097152e6:pieces20:").utf8)
        one.append(contentsOf: Insecure.SHA1.hash(data: payload))
        one.append(contentsOf: "ee".utf8)
        precondition(actual == one)

        // Preserve both newly appearing files and files that changed after
        // the save panel closed, even when the source itself stayed valid.
        let changed = Data("another writer".utf8)
        for existing in [false, true] {
            let destination = root.appendingPathComponent("concurrent-\(existing).torrent")
            if existing { try a.write(to: destination) }
            do {
                try TorrentCreation.create(from: file, at: destination, pieceSize: 16_384,
                                           trackers: "", isPrivate: false, format: .hybrid) { progress in
                    if progress == 0 { try? changed.write(to: destination, options: .atomic) }
                }
                preconditionFailure("Replaced a newer file")
            } catch is TorrentCreation.Problem {}
            let saved = try Data(contentsOf: destination)
            precondition(saved == changed)
        }
    }

    private static func testModernCreation() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("composer-v2-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("output.torrent")

        // These digests cover the complete bencoded torrent. The reference
        // is libtorrent 2.1.3 create_torrent with set_piece_hashes, retaining
        // its exact info and piece layers plus our fixed "created by" string.
        func check(_ name: String, payload: [String: Data], size: Int, pieces: Int64,
                   v2: String, hybrid: String) throws {
            for (relative, bytes) in payload {
                let url = root.appendingPathComponent(relative)
                try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try bytes.write(to: url)
            }
            let source = try TorrentCreation.inspect(root.appendingPathComponent(name))
            for format in [TorrentCreation.Format.v2, .hybrid] {
                precondition(source.count(for: size, format: format) == pieces)
                try TorrentCreation.create(from: source, at: target, pieceSize: size,
                                           trackers: "", isPrivate: false, format: format, progress: { _ in })
                let bytes = try Data(contentsOf: target)
                let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                precondition(digest == (format == .v2 ? v2 : hybrid), "\(name) \(format)")
            }
        }

        // Three pieces in one file need zero subtrees both within its final
        // piece and above the piece layer. Empty files have no pieces root.
        try check("demo", payload: [
            "demo/a": Data("abc".utf8),
            "demo/b": Data(repeating: 120, count: 2 * 65_536 + 213),
            "demo/sub/c": Data(repeating: 121, count: 65_536 - 100),
            "demo/z": Data()
        ], size: 65_536, pieces: 5,
            v2: "749d64a61853d8a75cf59002ef69c2acf00e66af5f39ed5673de0ca5707a14fc",
            hybrid: "0547770de03630a2813c36314cf469ab51e335535c5bbdac8587cf0792146462")

        // Component sorting differs from sorting full paths. Identical
        // payloads share a layer, and roots are sorted as unsigned bytes.
        try check("bundle", payload: [
            "bundle/dir/n": Data(repeating: 88, count: 33_000),
            "bundle/dir-a": Data(repeating: 89, count: 17_000),
            "bundle/dir.foo": Data(repeating: 88, count: 33_000),
            "bundle/zero": Data()
        ], size: 16_384, pieces: 8,
            v2: "10c0537febcbfbb2b29d85304c32dad49bcc2b3b359f02c9c7b8edfe4aafb3b6",
            hybrid: "7a3172dd3d9418cc3f66b5c0ae94b0667bf3a9eeeb9ceaf8939bc48e11168a96")

        // A single short file uses only the next power of two in blocks.
        // Its v1 hash in a hybrid never includes a padding file.
        try check("small", payload: ["small": Data(repeating: 90, count: 32_769)],
                  size: 262_144, pieces: 1,
                  v2: "1980328ad498bc09b685da7c02c63f37c4c26577069362f4582d46b4f5cff14e",
                  hybrid: "e8f128ceea97a0ffe9c4a30abc29f376009af6c93d6f9bda2800fd4b86ddb309")
    }
}
