// Run with tests/gui/run_swift_tests.sh --render. Force native layout in a
// hidden test window. No bridge, live session or downloads are involved.
import AppKit
import SwiftUI

private struct TestWindow: View {
    let store: GUIStore

    var body: some View {
        Component_TorrentBrowser(store: store, isDark: false)
    }
}

@main
struct SidebarRender {
    @MainActor static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        application.finishLaunching()
        var state = GUIState()
        let counts = [1_924, 2_904, 1_475, 25_390]
        let maps = counts.map { count in
            String(String(repeating: "3333001016003000", count: count / 16 + 1).prefix(count))
        }
        for (i, count) in counts.enumerated() {
            var row = Torrent(id: i, name: "Synthetic download \(i)", state: "downloading",
                              progress: 0.375, downloadRate: 131072, totalSize: Double(count * 16384),
                              peerCount: 14, pieceCount: count, verifiedPieces: count * 3 / 8)
            row.wantedBytes = row.totalSize
            row.wantedProgress = row.progress
            row.pieceLength = 16384
            row.pieceStrip = String(repeating: "AAABAAQQ0/AAgAABBw", count: 128)
            row.queuePosition = i
            state.torrents.append(row)
        }
        state.selectedTorrentId = 3
        state.detailTab = 4
        state.pieceMapData = maps[3]
        state.files = (0..<240).map { i in
            TorrentFile(index: i, path: "Season 1/Clip \(i).mp4", size: 1_048_576,
                        progress: 0.375, priority: "normal")
        }
        state.peers = (0..<80).map { i in
            PeerInfo(address: "192.0.2.\(i + 1):6881", client: "Test peer \(i + 1)",
                     progress: 0.6, flags: "DHT", source: i == 0 ? "Holepunch" : "PEX", transport: "uTP")
        }
        state.trackers = (0..<12).map { i in
            var tracker = TrackerInfo()
            tracker.url = "https://tracker-\(i).example.org/announce"
            tracker.status = "working"
            tracker.source = "Original"
            return tracker
        }
        let opened = DispatchTime.now().uptimeNanoseconds
        let store = GUIStore(initial: state)
        let controls = TorrentLibraryControls()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: TestWindow(store: store)
            .environmentObject(controls)
            .environmentObject(TorrentLocationFlow()))
        window.contentView = host
        // Force native view layout without opening the real application.
        func render() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
        }
        render()
        print("Initial window µs", (DispatchTime.now().uptimeNanoseconds - opened) / 1_000)
        // Include the first table construction in the cold number, never
        // in the repeat-switch samples. Every tab uses the same transfer.
        var tabs = Array(repeating: [UInt64](), count: 5)
        for _ in 0..<21 {
            for tab in TransferTab.allCases {
                autoreleasepool {
                    let start = DispatchTime.now().uptimeNanoseconds
                    store.state.detailTab = tab.rawValue
                    render()
                    tabs[tab.rawValue].append((DispatchTime.now().uptimeNanoseconds - start) / 1_000)
                }
            }
        }
        for tab in TransferTab.allCases {
            let values = tabs[tab.rawValue], repeats = values.dropFirst().sorted()
            print(tab.title, "µs first", values[0], "repeat median", repeats[10], "p95", repeats[18])
        }
        func measure(_ name: String, _ update: (Int, inout GUIState) -> Void) {
            var samples = [UInt64]()
            var cpu = [UInt64]()
            for i in 0..<66 {
                autoreleasepool {
                    var next = store.state
                    update(i, &next)
                    let start = DispatchTime.now().uptimeNanoseconds
                    let thread = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    store.state = next
                    render()
                    let used = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - thread
                    let dt = DispatchTime.now().uptimeNanoseconds - start
                    if i >= 6 {
                        samples.append(dt / 1_000)
                        cpu.append(used / 1_000)
                    }
                }
            }
            samples.sort()
            cpu.sort()
            print(name, "µs, CPU median", cpu[30], "p95", cpu[56],
                  "wall median", samples[30], "p95", samples[56], "worst", samples.last!)
        }
        measure("Switch") { i, next in
            let id = i % counts.count
            next.selectedTorrentId = id
            next.pieceMapData = maps[id]
            next.files = [TorrentFile(path: next.torrents[id].name, size: next.torrents[id].totalSize)]
        }
        store.state.selectedTorrentId = 3
        store.state.pieceMapData = maps[3]
        render()
        measure("Other row") { i, next in
            next.torrents[0].downloadRate += 131072
            next.statusDownRate += 131072
        }
        measure("Requests") { i, next in
            next.pieceRequests = "\(i):3:1:4:peer"
        }
        measure("One piece") { i, next in
            var bytes = Array(next.pieceMapData.utf8)
            bytes[i * 19] = bytes[i * 19] == 51 ? 48 : 51
            next.pieceMapData = String(decoding: bytes, as: UTF8.self)
        }
        var peers = state.peers
        var next = store.state
        next.peers = peers
        next.detailTab = 2
        store.state = next
        render()
        measure("One peer") { i, next in
            peers[i % 5].downloadRate += 131072
            next.peers = peers
        }
        measure("Busy peers") { _, next in
            for i in peers.indices { peers[i].downloadRate += 131072 }
            next.peers = peers
        }
        measure("Peer activity") { tick, next in
            for i in peers.indices {
                peers[i].flags = (tick + i).isMultiple(of: 2) ? "DUSEHTPX" : "duHTPX"
                peers[i].downloadRate += 131072
            }
            next.peers = peers
        }
        measure("Peer reorder") { _, next in
            peers.append(peers.removeFirst())
            next.peers = peers
        }
    }
}
