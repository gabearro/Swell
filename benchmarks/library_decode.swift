// Run with GUI_CLI=/path/to/gui tests/gui/run_swift_tests.sh --benchmark
// Exercises the generated receiver. No bridge, network, or window is opened.
import Foundation

private struct RowUpdate: Encodable {
    let previousCount: Int
    let indices: [Int]
    let items: [Torrent]
}

private struct AppendUpdate: Encodable {
    let previousCount: Int
    let removeFirst = 0
    let items: [Torrent]
}

@main
struct LibraryDecode {
    @MainActor static func main() throws {
        let count = 500
        let target = count / 2
        var state = GUIState()
        state.torrents = (0..<count).map {
            Torrent(id: $0, name: "Linux \($0)", state: "seeding", progress: 1)
        }
        let encoder = JSONEncoder()
        var next = state.torrents
        next[target].uploadRate = 131_072
        let full = try encoder.encode(next)
        let update = try encoder.encode(RowUpdate(previousCount: count, indices: [target],
                                                 items: [next[target]]))
        for (kind, data) in [(UInt8(5), full), (UInt8(7), update)] {
            var samples: [UInt64] = []
            for _ in 0..<31 {
                state.torrents[target].uploadRate = 0
                // GUIStore holds the old value until it publishes the new state.
                let previous = state
                let start = DispatchTime.now().uptimeNanoseconds
                let applied = guiBridgeApplyPatchField(state: &state, fieldId: 1,
                                                       valueType: kind, payload: data)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                if !applied && kind == 7 {
                    print("This generator supports only full library updates.")
                    return
                }
                precondition(applied && previous.torrents[target].uploadRate == 0)
                precondition(state.torrents[target].uploadRate == 131_072)
                precondition(state.torrents.count == count && state.torrents[target - 1].id == target - 1)
                samples.append(elapsed)
            }
            samples.sort()
            print(kind == 5 ? "Full library" : "One row", data.count, "bytes, median",
                  samples[samples.count / 2] / 1_000, "µs")
        }
        try measureAppends()
        measureFilteredRows()
        measureStrip()
    }

    @MainActor private static func measureAppends() throws {
        var original = GUIState()
        original.torrents = (0..<10_000).map {
            Torrent(id: $0, name: "Archive \($0)", state: "paused", progress: 0.25)
        }
        let rows = (10_000..<10_008).map { Torrent(id: $0, name: "New \($0)", state: "paused") }
        let full = try JSONEncoder().encode(original.torrents + rows)
        let delta = try JSONEncoder().encode(AppendUpdate(previousCount: original.torrents.count, items: rows))
        for (kind, data) in [(UInt8(5), full), (UInt8(6), delta)] {
            var samples: [UInt64] = []
            for _ in 1...7 {
                var test = original
                let start = DispatchTime.now().uptimeNanoseconds
                let applied = guiBridgeApplyPatchField(state: &test, fieldId: 1, valueType: kind, payload: data)
                samples.append(DispatchTime.now().uptimeNanoseconds - start)
                precondition(applied && test.torrents.count == 10_008 && original.torrents.count == 10_000)
                precondition(test.torrents.first?.id == 0 && test.torrents.last?.id == 10_007)
            }
            print(kind == 5 ? "Republish" : "Append only", "8 into 10,000 rows,", data.count, "bytes, median",
                  samples.sorted()[3] / 1_000, "µs")
        }
    }

    @MainActor private static func measureStrip() {
        let payload = String(repeating: "AAABAAQQ0/AAgAABBw", count: 128)
        let checks = "0,64,200,7201,589229,999999"
        var samples: [UInt64] = []
        var marked = 0
        for i in 0...1_000 {
            let start = DispatchTime.now().uptimeNanoseconds
            let columns = PieceStrip.columns(payload, pieceCount: 1_000_000, recentChecks: checks,
                                             pixelWidth: 450 + i % 101)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            precondition(columns.count == 450 + i % 101)
            marked += columns.filter(\.recent).count
            if i > 0 { samples.append(elapsed) }
        }
        precondition(marked > 1_000)
        print("One million pieces, 450–550 px, median strip decode", samples.sorted()[500], "ns")
    }

    @MainActor private static func measureFilteredRows() {
        var index = LibraryIndex()
        var torrents = (0..<10_000).map { id in
            Torrent(id: id, name: (id.isMultiple(of: 10) ? "Archive " : "Sample ") + String(id),
                    infoHash: String(id), state: "seeding", uploadRate: Double(id))
        }
        var samples: [UInt64] = []
        for i in 0...31 {
            let fast = i.isMultiple(of: 2)
            torrents[0].uploadRate = fast ? 20_000 : 0
            let start = DispatchTime.now().uptimeNanoseconds
            let rows = index.rows(torrents, order: .speed, query: "archive", filter: .seeding)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            precondition(rows.count == 1_000 && rows.first?.id == (fast ? 0 : 9_990))
            if i > 0 { samples.append(elapsed) }
        }
        print("Filtered speed sort, 10,000 rows, median", samples.sorted()[15] / 1_000, "µs")
        samples.removeAll(keepingCapacity: true)
        // Player, graph and inspector updates can redraw the sidebar without
        // touching the array of transfers or the current library filters.
        for _ in 0...100 {
            let start = DispatchTime.now().uptimeNanoseconds
            let rows = index.rows(torrents, order: .speed, query: "archive", filter: .seeding)
            samples.append(DispatchTime.now().uptimeNanoseconds - start)
            precondition(rows.count == 1_000 && rows.first?.id == 9_990)
        }
        print("Unchanged filtered library, 10,000 rows, median", samples.sorted()[50], "ns")
    }
}
