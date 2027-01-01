// Exercise Swell's real bridge, store and SwiftUI library in a hidden window.
// The Python driver owns the temporary library and verifies received payload.
import AppKit
import Combine
import SwiftUI

@main
struct SeedingStore {
    private static func cpuSeconds() -> Double {
        var usage = rusage()
        precondition(getrusage(RUSAGE_SELF, &usage) == 0)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    }

    private enum Failure: Error { case timeout(String) }

    @MainActor private static func waitUntil(_ stage: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !ready() {
            if ContinuousClock.now > deadline { throw Failure.timeout(stage) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @MainActor private static func measure(count: Int, seconds: Int) async throws {
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let location = TorrentLocationFlow()
        let window = NSWindow(contentRect: NSRect(x: -2500, y: -2500, width: 1150, height: 750),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Component_TorrentBrowser(store: store, isDark: false)
            .environmentObject(controls).environmentObject(location))
        location.anchor = window.contentView
        window.orderBack(nil)
        store.send(.startPoll)
        try await waitUntil("restoring paused transfers") {
            store.state.torrents.count == count &&
                store.state.torrents.allSatisfy { !$0.openingSource && $0.state == "paused" }
        }
        let rows = store.state.torrents
        precondition(!store.state.portMappingEnabled && !store.state.dhtEnabled && store.state.incomingPeersEnabled)
        store.send(.selectTorrent(torrentId: rows[0].id))
        // Stagger the clients so their one-second samples arrive out of phase.
        for row in rows {
            store.send(.resumeTorrent(torrentId: row.id))
            try await Task.sleep(for: .milliseconds(29))
        }
        try await waitUntil("starting seeds") { store.state.torrents.allSatisfy { $0.state == "seeding" } }
        try Data().write(to: URL(fileURLWithPath: "ready"))
        try await waitUntil("connecting peers") { store.state.torrents.allSatisfy { $0.peerCount == 1 } }
        try await Task.sleep(for: .seconds(3))
        // Count actual store changes, excluding startup and file checks.
        var updates = 0, readings = 0
        let observation = store.$state.dropFirst().sink { next in
            updates += 1
            if store.state.transferActivity != next.transferActivity { readings += 1 }
        }
        let start = ProcessInfo.processInfo.systemUptime, cpu = cpuSeconds()
        let sent = store.state.torrents.map(\.uploaded).reduce(0, +)
        try await Task.sleep(for: .seconds(seconds))
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let percent = (cpuSeconds() - cpu) * 100 / elapsed
        observation.cancel()
        precondition(store.state.torrents.count == count &&
                     store.state.torrents.allSatisfy { $0.peerCount == 1 && $0.state == "seeding" })
        let bytes = store.state.torrents.map(\.uploaded).reduce(0, +) - sent
        print(String(format: "Seeds %d · %.1f s · CPU %.2f%% · %.2f updates/s · %.2f chart changes/s · %.1f KiB/s in snapshots",
                     count, elapsed, percent, Double(updates) / elapsed, Double(readings) / elapsed, bytes / 1024 / elapsed))
        window.orderOut(nil)
        await withCheckedContinuation { done in store.shutdown { done.resume() } }
    }

    @MainActor static func main() {
        let env = ProcessInfo.processInfo.environment, files = FileManager.default
        guard CommandLine.arguments.count == 3,
              let count = Int(CommandLine.arguments[1]), count > 0,
              let seconds = Int(CommandLine.arguments[2]), (10...120).contains(seconds),
              let home = env["HOME"], home == files.currentDirectoryPath, home == env["CFFIXED_USER_HOME"],
              URL(fileURLWithPath: home).lastPathComponent.hasPrefix("swell-seeds-"),
              let bridge = env["GUI_BRIDGE_DYLIB"], files.fileExists(atPath: bridge),
              files.fileExists(atPath: "Library/Application Support/CpsTorrent/session.json"),
              files.fileExists(atPath: "loopback-only.txt") else { exit(2) }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.finishLaunching()
        Task {
            do {
                try await measure(count: count, seconds: seconds)
                exit(0)
            } catch {
                print("Seeding probe failed", error)
                exit(3)
            }
        }
        app.run()
    }
}
