import Foundation

extension TorrentLibraryTests {
    @MainActor static func testBridgeRows() throws {
        // This wrapper shares the exact prod bridge source. Ask it for pure
        // synthetic snapshots before GUIStore starts its event loop.
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).deletingLastPathComponent()
        guard let library = dlopen(CommandLine.arguments[1], RTLD_NOW | RTLD_LOCAL),
              let symbol = dlsym(library, "swell_test_rows") else {
            preconditionFailure("Missing test row writer")
        }
        let writeRows = unsafeBitCast(symbol, to: (@convention(c) (UnsafePointer<CChar>) -> Int32).self)
        precondition(root.path.withCString { writeRows($0) } == 1)
        // The active library is subsequently reused for the GUIStore checks.
        defer { LibraryRowTransition.clear() }
        var original = GUIState(), compact = GUIState()
        func fixture(_ name: String, _ ext: String) throws -> Data {
            try Data(contentsOf: root.appendingPathComponent(name + "." + ext))
        }
        func apply(_ data: Data, to state: inout GUIState, field: UInt16) -> Bool {
            guiBridgeApplyPatchField(state: &state, fieldId: field, valueType: data.first!,
                                     payload: Data(data.dropFirst()))
        }
        func parity(_ name: String, _ id: UInt16 = 1) throws {
            let legacy = try fixture(name, "json")
            let bytes = try fixture(name, "rows")
            precondition(legacy[0] != bytes[0])
            let last = compact.torrents
            let lastOriginal = original.torrents
            precondition(apply(legacy, to: &original, field: id), name)
            if name == "delta" {
                precondition(LibraryRowTransition.changedOffsets(from: lastOriginal,
                    to: original.torrents) == [0, 2])
            }
            // Every truncated prefix, including the last row's missing
            // terminator, must leave the entire old array intact.
            let previous = compact
            for n in 1..<bytes.count {
                precondition(!apply(Data(bytes.prefix(n)), to: &compact, field: id), name)
            }
            for bad in [bytes + Data([0]), Data([bytes[0], bytes[1] ^ 1]) + bytes.dropFirst(2)] {
                precondition(!apply(bad, to: &compact, field: id), name)
            }
            precondition(previous.torrents == compact.torrents && previous.files == compact.files &&
                         previous.peers == compact.peers && previous.trackers == compact.trackers)
            precondition(apply(bytes, to: &compact, field: id), name)
            precondition(original.torrents == compact.torrents && original.files == compact.files &&
                         original.peers == compact.peers && original.trackers == compact.trackers, name)
            if name == "delta" {
                precondition(LibraryRowTransition.changedOffsets(from: last, to: compact.torrents) == [0, 2])
                precondition(LibraryRowTransition.changedOffsets(from: lastOriginal, to: compact.torrents) == nil)
            }
        }
        try parity("empty")
        try parity("torrents")
        precondition(compact.torrents[0].activeTimers?.download == 256)
        precondition(compact.torrents[0].introductionStats?.dhtIntroduced == 1)
        precondition(compact.torrents[0].webSourceStats?.bytes == 524_288)
        precondition(compact.torrents[0].completionDestination?.driveID == "SSD")
        precondition(compact.torrents[0].name == "Café 🌊\n\"1")
        precondition(compact.torrents[0].uploaded == 5_000_000_000.0)
        precondition(compact.torrents[1].seedCount == -1)
        let before = compact.torrents
        let delta = try fixture("delta", "rows")
        // Byte 19 changes the first indexed item's ID from 1 to 2 while
        // keeping a correct count, schema and offset.
        for (index, value) in [(5, 3), (6, 9), (10, 255), (14, 4), (18, 127), (19, 2)] {
            var damaged = delta
            damaged[index] = UInt8(value)
            precondition(!apply(damaged, to: &compact, field: 1) && compact.torrents == before)
        }
        try parity("delta")
        precondition(compact.torrents[0].activeTimers == nil && compact.torrents[0].webSourceStats == nil &&
                     compact.torrents[0].completionDestination == nil && compact.torrents[2].name == "Changed")
        try parity("append")
        let append = try fixture("append", "rows")
        precondition(!apply(append, to: &compact, field: 1) && compact.torrents.count == 5)
        precondition(!apply(delta, to: &compact, field: 1) && compact.torrents.count == 5)
        precondition(!apply(append, to: &compact, field: 3) && compact.files.isEmpty)
        var duplicate = append
        duplicate[15] = 4
        var smaller = GUIState()
        smaller.torrents = before
        precondition(!apply(duplicate, to: &smaller, field: 1) && smaller.torrents == before)

        // Simulate a dropped append, then malformed and stale deltas on
        // the actual generated GUIStore. A partial response must not commit
        // either the new rows or their receipt.
        let store = GUIStore()
        let runtime = GUIRuntime(store: store)
        func frame(_ ticket: UInt16, _ fields: [(UInt16, Data)]) -> Data {
            var data = Data()
            func word(_ n: UInt16) { withUnsafeBytes(of: n.littleEndian) { data.append(contentsOf: $0) } }
            word(UInt16(fields.count))
            word(ticket)
            for (id, value) in fields {
                word(id)
                data.append(value[0])
                data.append(0)
                withUnsafeBytes(of: UInt32(value.count - 1).littleEndian) { data.append(contentsOf: $0) }
                data.append(value.dropFirst())
            }
            return data
        }
        let full = try fixture("torrents", "rows")
        runtime.deliverFixture(frame(1, [(1, full)]))
        precondition(store.state.torrents == before && store.state.swellRowReceipt == 1)
        runtime.deliverFixture(frame(3, [(1, delta)]))
        runtime.deliverFixture(frame(2, [(1, delta), (3, append)]))
        runtime.deliverFixture(Data(frame(2, [(1, append)]).dropLast()))
        precondition(store.state.torrents == before && store.state.swellRowReceipt == 1)
        let receipt = runtime.pollFixture(store.state)
        precondition(receipt.count == 24 && receipt[4] == 1 && receipt[8] == 1 && receipt[16] == 1)
        runtime.deliverFixture(frame(0x8004, [(1, full)]))
        runtime.deliverFixture(frame(5, [(1, delta)]))
        precondition(store.state.torrents[2].name == "Changed" && store.state.swellRowReceipt == 5)
        runtime.deliverFixture(frame(6, [(1, append)]))
        precondition(store.state.torrents == compact.torrents && store.state.swellRowReceipt == 6)
        runtime.deliverFixture(frame(5, [(1, full)]))
        precondition(store.state.torrents == compact.torrents && store.state.swellRowReceipt == 6)
        var cursor: UInt16 = 0x7fff
        precondition(SwellRowReceipt.accept(1, into: &cursor) && cursor == 1)
        precondition(!SwellRowReceipt.accept(0x8000, into: &cursor))
        print("PASS: generated store rejects partial and out-of-order updates and acknowledges recovered rows")
        try parity("files", 3)
        try parity("file-delta", 3)
        precondition(compact.files[0].index == 0 && compact.files[0].progress == 1)
        try parity("peers", 4)
        precondition(compact.peers[1].inbound)
        try parity("peer-delta", 4)
        precondition(!compact.peers[1].inbound)
        try parity("trackers", 5)
        precondition(!compact.trackers[0].url.contains("hidden") && compact.trackers[0].completed == -1)
        try parity("empty")
        precondition(compact.torrents.isEmpty)
        print("PASS: Nim and Swift agree on full, indexed, appended and cleared rows, including rejected frames")
        let start = try fixture("start", "graph")
        let step = try fixture("step", "graph")
        let events = try fixture("event", "graph")
        let pair = try fixture("pair", "graph")
        let repair = try fixture("repair", "graph")
        let legacy = try fixture("legacy", "graph")
        func summary(_ value: GUIState) -> TransferTrace {
            TransferTrace.resolve(value, value.transferActivity, for: 91)!
        }
        precondition(step.count < 1024 && start.count > 40_000)
        precondition(!apply(step, to: &compact, field: 62))
        precondition(apply(start, to: &compact, field: 62))
        let old = compact
        let oldKey = old.transferActivity
        precondition(summary(old).samples.count == 120 && summary(old).events.count == 64)
        precondition(!apply(events, to: &compact, field: 62))
        precondition(!apply(Data(step.dropLast()), to: &compact, field: 62))
        precondition(oldKey == compact.transferActivity && summary(old).samples.first?.requests == 1)
        precondition(apply(step, to: &compact, field: 62))
        precondition(!apply(step, to: &compact, field: 62))
        precondition(!apply(start, to: &compact, field: 62))
        precondition(TransferTrace.resolve(compact, oldKey, for: 91) == nil)
        precondition(TransferTrace.resolve(compact, compact.transferActivity, for: 44) == nil)
        precondition(summary(compact).samples.first?.requests == 2 && summary(compact).events.count == 64)
        precondition(apply(events, to: &compact, field: 62))
        precondition(summary(compact).events.contains { $0.message == "Tracker replied" })
        precondition(apply(pair, to: &compact, field: 62))
        let trace = summary(compact)
        precondition(trace.samples.count == 120 && trace.samples.last?.requests == 123)
        precondition(summary(old).samples.first?.requests == 1 && summary(old).samples.last?.requests == 120)
        var lost = old
        precondition(!apply(pair, to: &lost, field: 62))
        precondition(apply(repair, to: &lost, field: 62))
        precondition(apply(legacy, to: &compact, field: 62))
        for value in [lost, compact] {
            let recovered = summary(value)
            precondition(recovered.samples.map { $0.time } == trace.samples.map { $0.time })
            precondition(recovered.events.map { $0.message } == trace.events.map { $0.message })
            precondition(recovered.diagnosis == trace.diagnosis)
        }
        precondition(compact.swellTrace == nil)
        precondition(!apply(start, to: &compact, field: 62) && compact.swellTrace == nil)
        precondition(!apply(pair, to: &compact, field: 62))
        precondition(apply(repair, to: &compact, field: 62))
        print("PASS: Overview keeps 120 actual samples, rejects replay and repairs missed or truncated updates")
    }
}
