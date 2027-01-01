// Exercise Swell's real bridge, store and SwiftUI library in a hidden window.
// The Python driver owns the temporary library and verifies received payload.
import AppKit
import Combine
import Darwin
import SwiftUI

@main
struct SeedingStore {
    // Wall-clock CPU varies with load and core frequency. Report the work
    // retired and interrupt wakeups, too, without polling during the trial.
    private static func counters() -> rusage_info_v4? {
        var info = rusage_info_v4()
        let code = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return code == 0 ? info : nil
    }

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

    @MainActor private static func measure(count: Int, seconds: Int, tab: TransferTab,
                                           download: Bool, covered: Bool) async throws {
        let store = covered ? GUIStore.libraryScene() : GUIStore()
        let window = NSWindow(contentRect: NSRect(x: -2500, y: -2500, width: 1150, height: 750),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        if covered {
            // Exercise the real window attachment, dialogs, drive monitor,
            // desktop subscriptions and watchdog without a visible window.
            window.contentView = NSHostingView(rootView: Component_TorrentApp(store: store))
        } else {
            // Keep the offscreen rendering benchmark live even on CI hosts
            // where AppKit marks every window occluded.
            window.contentView = NSHostingView(rootView: Component_TorrentBrowser(store: store, isDark: false)
                .environmentObject(TorrentLibraryControls()).environmentObject(TorrentLocationFlow()))
            store.send(.startPoll)
        }
        window.orderBack(nil)
        try await waitUntil("restoring paused transfers") {
            store.state.torrents.count == count &&
                store.state.torrents.allSatisfy { !$0.openingSource && $0.state == "paused" }
        }
        let rows = store.state.torrents
        precondition(!store.state.portMappingEnabled && !store.state.dhtEnabled && store.state.incomingPeersEnabled)
        store.send(.selectTorrent(torrentId: rows[0].id))
        store.send(.setDetailTab(tab: tab.rawValue))
        // Stagger the clients so their one-second samples arrive out of phase.
        for row in rows {
            store.send(.resumeTorrent(torrentId: row.id))
            try await Task.sleep(for: .milliseconds(29))
        }
        let seedPeers = Int(ProcessInfo.processInfo.environment["SWELL_TEST_SEED_PEERS"] ?? "0") ?? 0
        let mixed = seedPeers > 0
        precondition(!mixed || (download && count == 2))
        func running(connected: Bool) -> Bool {
            let current = store.state.torrents
            return current.count == count && current.indices.allSatisfy { i in
                let seeding = mixed ? i == 1 : !download
                let peers = mixed && seeding ? seedPeers : 1
                return current[i].id == rows[i].id && current[i].state == (seeding ? "seeding" : "downloading")
                    && (!connected || current[i].peerCount == peers)
            }
        }
        try await waitUntil("starting transfers and verifying the initial files") {
            // The state and the completed verification snapshot can arrive on
            // separate ticks. Start the remote peers only after both arrive.
            store.state.detailTab == tab.rawValue && running(connected: false)
                && (!mixed || store.state.torrents[0].verifiedPieces == 1600)
        }
        try Data().write(to: URL(fileURLWithPath: "ready"))
        try await waitUntil("connecting peers") { running(connected: true) }
        if covered {
            precondition(!TorrentDesktop.shared.menuEnabled)
            window.orderOut(nil)
            try await waitUntil("hiding all windows") { store.libraryWindow.covered }
        }
        try await Task.sleep(for: .seconds(3))
        // Count actual store changes, excluding startup and file checks.
        var updates = 0, readings = 0
        let observation = store.$state.dropFirst().sink { next in
            updates += 1
            if store.state.transferActivity != next.transferActivity { readings += 1 }
        }
        func payload() -> Double { store.state.torrents.reduce(0) { $0 + (download && !mixed ? $1.downloaded : $1.uploaded) } }
        let start = ProcessInfo.processInfo.systemUptime, cpu = cpuSeconds(), prior = counters()
        let initialDownload = store.state.torrents[0].downloaded
        let before = payload()
        try await Task.sleep(for: .seconds(seconds))
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let percent = (cpuSeconds() - cpu) * 100 / elapsed
        let after = counters()
        observation.cancel()
        precondition(running(connected: true))
        let bytes = payload() - before
        if download { precondition(bytes > 0 && store.state.torrents[0].verifiedPieces > 0) }
        if mixed {
            let received = store.state.torrents[0].downloaded - initialDownload
            precondition(received > 0)
            print(String(format: "Work · %d peers on the seed · %.1f KiB/s down", seedPeers, received / 1024 / elapsed))
        }
        print(String(format: "%@ %d · %.1f s · CPU %.2f%% · %.2f updates/s · %.2f chart changes/s · %.1f KiB/s in snapshots",
                     mixed ? "Mixed" : download ? "Downloads" : "Seeds", count, elapsed, percent,
                     Double(updates) / elapsed, Double(readings) / elapsed, bytes / 1024 / elapsed))
        if let prior, let after, after.ri_instructions > prior.ri_instructions {
            let instructions = Double(after.ri_instructions - prior.ri_instructions) / elapsed / 1e6
            let wakeups = Double(after.ri_interrupt_wkups - prior.ri_interrupt_wkups) / elapsed
            print(String(format: "Work · %@ · %@ · %.1f M instructions/s · %.1f interrupt wakeups/s · %.1f MiB footprint",
                         tab.title, covered ? "covered" : "rendering", instructions, wakeups,
                         Double(after.ri_phys_footprint) / 1_048_576))
        }
        if covered {
            precondition(readings == 0, "Hidden Overview still received chart patches")
            store.libraryWindow.setCovered(false, in: store)
            switch tab {
            case .overview:
                try await waitUntil("restoring activity") {
                    guard let trace = store.state.swellTrace?.trace, trace.id == rows[0].id,
                          let first = trace.samples.first, let last = trace.samples.last else { return false }
                    return last.time - first.time >= elapsed - 2
                }
                print("Work · restored \(store.state.swellTrace!.trace.samples.count) samples on reveal")
            case .peers:
                try await waitUntil("restoring peers") { store.state.peers.count == 1 }
            default: break
            }
        }
        window.orderOut(nil)
        await withCheckedContinuation { done in store.shutdown { done.resume() } }
    }

    @MainActor static func main() {
        let env = ProcessInfo.processInfo.environment, files = FileManager.default
        guard CommandLine.arguments.count == 6,
              let count = Int(CommandLine.arguments[1]), count > 0,
              let seconds = Int(CommandLine.arguments[2]), (10...120).contains(seconds),
              let index = Int(CommandLine.arguments[3]), let tab = TransferTab(rawValue: index),
              let download = Bool(CommandLine.arguments[4]), let covered = Bool(CommandLine.arguments[5]),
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
                try await measure(count: count, seconds: seconds, tab: tab, download: download, covered: covered)
                exit(0)
            } catch {
                print("Seeding probe failed", error)
                exit(3)
            }
        }
        app.run()
    }
}
