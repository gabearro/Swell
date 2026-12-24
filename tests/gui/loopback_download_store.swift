// Drive normal GUIStore selection and detail updates while loopback_priorities.py
// supplies the transfers. Measure action dispatch separately from rendering.
import Foundation

@main
struct DownloadStoreProbe {
    static func report(_ value: String) {
        FileHandle.standardOutput.write(Data((value + "\n").utf8))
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
        let store = GUIStore()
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
