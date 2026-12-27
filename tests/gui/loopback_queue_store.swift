// Watch the real GUIStore while private loopback peers exercise the queue.
// The fixture names and order match loopback_queue.py.
import AppKit

@main
struct QueueStore {
    static func report(_ value: String) {
        FileHandle.standardOutput.write(Data((value + "\n").utf8))
    }

    @MainActor static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        let files = FileManager.default
        guard let home = env["HOME"], home == files.currentDirectoryPath,
              home == env["CFFIXED_USER_HOME"],
              URL(fileURLWithPath: home).lastPathComponent.hasPrefix("swell-queue-"),
              let bridge = env["GUI_BRIDGE_DYLIB"], files.fileExists(atPath: bridge),
              files.fileExists(atPath: "Library/Application Support/CpsTorrent/session.json"),
              files.fileExists(atPath: "loopback-only.txt") else {
            report("Expected the disposable queue test session")
            exit(2)
        }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let store = GUIStore()
        store.send(.startPoll)
        let clock = ContinuousClock()
        let start = clock.now
        var last = "", step = 0
        while !files.fileExists(atPath: "shutdown") && clock.now - start < .seconds(165) {
            try await Task.sleep(for: .milliseconds(50))
            let rows = store.state.torrents
            guard rows.count == 6 else { continue }
            let summary = rows.map { $0.queueYielded ? "standby" : $0.state }.joined(separator: " ")
            if summary != last {
                report("STATE \(clock.now - start) \(summary)")
                last = summary
            }
            precondition(rows.filter { $0.state == "downloading" }.count <= 4, summary)
            precondition(!rows.contains { $0.state == "error" }, "\(rows.map(\.errorText))")
            guard rows[5].state == "seeding", rows[1...3].allSatisfy({ $0.state == "downloading" })
            else { continue }
            if step == 0 && rows[0].state == "downloading" && rows[4].state == "queued" &&
                !rows.prefix(4).contains(where: \.openingSource) {
                precondition(store.state.maxConcurrent == "4" && store.state.automaticQueue)
                precondition(!store.state.portMappingEnabled && !store.state.dhtEnabled)
                precondition(!rows[0].queueYielded && !rows[4].queueYielded)
                step = 1
                report("STORE ready")
            } else if step == 1 && rows[0].queueYielded && rows[4].state == "downloading" {
                precondition(rows[1...3].allSatisfy { $0.verifiedPieces > 0 })
                precondition(rows[0].downloaded == 0)
                step = 2
                report("STORE yielded")
            } else if step == 2 && rows[0].queueYielded && rows[4].verifiedPieces > 0 {
                step = 3
                report("STORE replacement")
            } else if step == 3 && !rows[0].queueYielded && rows[0].state == "downloading" {
                precondition(rows[4].state == "queued")
                step = 4
                report("STORE woke")
            } else if step == 4 && rows[0].state == "seeding" && rows[4].state == "downloading" {
                step = 5
                report("STORE finished")
            }
        }
        await withCheckedContinuation { done in store.shutdown { done.resume() } }
        if step != 5 || !files.fileExists(atPath: "shutdown") { exit(3) }
    }
}
