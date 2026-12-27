// Drive normal GUIStore selection and detail updates while loopback_priorities.py
// supplies the transfers. Measure action dispatch separately from rendering.
import AppKit
import Darwin

@main
struct DownloadStoreProbe {
    static func report(_ value: String) {
        FileHandle.standardOutput.write(Data((value + "\n").utf8))
    }

    // Block only the disposable GUI thread. The transfer worker must keep
    // measuring and a single catch-up poll must retain those readings.
    @MainActor static func checkDelayedDisplay(_ store: GUIStore, id: Int) async throws {
        store.send(.selectTorrent(torrentId: id))
        store.send(.setDetailTab(tab: 0))
        try await Task.sleep(for: .seconds(5))
        let start = Date().timeIntervalSince1970
        usleep(6_500_000)
        let end = Date().timeIntervalSince1970
        try await Task.sleep(for: .seconds(2))
        guard let trace = TransferTrace.resolve(store.state, store.state.transferActivity, for: id) else {
            report("STORE RESULT no activity for the selected download")
            exit(4)
        }
        let readings = trace.samples.compactMap(\.clockTime).filter { $0 > start && $0 < end }
        let times = trace.samples.map(\.time)
        let gap = zip(times, times.dropFirst()).map { $1 - $0 }.max() ?? 0
        let warnings = trace.history(kind: "sampling").map(\.message)
        report("STORE RESULT display delayed \(end - start)s, readings=\(readings.count) largestGap=\(gap)s \(warnings)")
        guard readings.count >= 4, gap < 2.5, warnings.contains(where: { $0.contains("display") }) else { exit(4) }
    }

    @MainActor static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        let files = FileManager.default
        guard CommandLine.arguments.count == 2,
              let count = Int(CommandLine.arguments[1]), count > 0,
              let home = env["HOME"], home == files.currentDirectoryPath,
              home == env["CFFIXED_USER_HOME"],
              URL(fileURLWithPath: home).lastPathComponent.hasPrefix("cps-limits-"),
              let bridge = env["GUI_BRIDGE_DYLIB"], files.fileExists(atPath: bridge),
              files.fileExists(atPath: "Library/Application Support/CpsTorrent/session.json"),
              files.fileExists(atPath: "loopback-only.txt") else {
            report("Expected the disposable loopback test session")
            exit(2)
        }
        let delayDisplay = env["CPS_TEST_DELAY_DISPLAY"] == "1"
        if delayDisplay { NSApplication.shared.setActivationPolicy(.prohibited) }
        let store = GUIStore()
        if delayDisplay { TorrentDesktop.shared.start(store) {} }
        store.send(.startPoll)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(85))
        var next = clock.now
        var started = false, switches = 0, progress = 0
        var longest = Duration.zero, total = Duration.zero
        while !files.fileExists(atPath: "shutdown") && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            let items = store.state.torrents
            guard items.count == count else { continue }
            if !started && items.allSatisfy({ !$0.openingSource && $0.state == "downloading" }) {
                precondition(!store.state.portMappingEnabled && !store.state.dhtEnabled &&
                             store.state.incomingPeersEnabled)
                precondition(items.allSatisfy { $0.errorText.isEmpty })
                started = true
                report("STORE READY")
                if delayDisplay { try await checkDelayedDisplay(store, id: items[0].id) }
            }
            guard started else { continue }
            if items.allSatisfy({ $0.progress > 0 && $0.downloaded > 0 }) { progress += 1 }
            if clock.now >= next {
                let begin = clock.now
                store.send(.selectTorrent(torrentId: items[switches % count].id))
                store.send(.setDetailTab(tab: switches.isMultiple(of: 2) ? 2 : 4))
                let elapsed = begin.duration(to: clock.now)
                longest = max(longest, elapsed)
                total += elapsed
                switches += 1
                next = begin.advanced(by: .milliseconds(210))
            }
        }
        report("STORE RESULT switches=\(switches) meanDispatch=\(total / max(1, switches)) maxDispatch=\(longest) progressPolls=\(progress)")
        await withCheckedContinuation { done in store.shutdown { done.resume() } }
        if !started || progress < 5 || switches < count || !files.fileExists(atPath: "shutdown") { exit(3) }
    }
}
