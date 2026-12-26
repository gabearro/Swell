// Observe the generated store without opening an app window. The Python
// fixture owns the isolated session, libtorrent seed and byte comparison.
import Foundation

@main
struct TransportStoreProbe {
    static func report(_ value: String) {
        FileHandle.standardOutput.write(Data((value + "\n").utf8))
    }

    @MainActor static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        let files = FileManager.default
        guard let home = env["HOME"], home == files.currentDirectoryPath,
              home == env["CFFIXED_USER_HOME"],
              URL(fileURLWithPath: home).lastPathComponent.hasPrefix("cps-transport-"),
              let bridge = env["GUI_BRIDGE_DYLIB"], files.fileExists(atPath: bridge),
              files.fileExists(atPath: "Library/Application Support/CpsTorrent/session.json"),
              files.fileExists(atPath: "loopback-only.txt") else {
            report("Expected the disposable transport test session")
            exit(2)
        }
        let store = GUIStore()
        store.send(.startPoll)
        var ready = false, verified = false
        var seen = Set<String>()
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        while !files.fileExists(atPath: "shutdown") && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
            guard let transfer = store.state.torrents.first else { continue }
            if !transfer.errorText.isEmpty {
                report("STORE ERROR " + transfer.errorText)
                break
            }
            if !ready && !transfer.openingSource && transfer.state == "downloading" {
                let state = store.state
                guard state.torrents.count == 1, transfer.name == "loop-test.bin",
                      state.incomingPeersEnabled, !state.portMappingEnabled, !state.dhtEnabled,
                      !state.pexEnabled, !state.lsdEnabled, !state.webSeedEnabled else {
                    report("STORE ERROR unexpected transfer or network settings")
                    break
                }
                store.send(.selectTorrent(torrentId: transfer.id))
                store.send(.setDetailTab(tab: 2))
                ready = true
                report("STORE READY")
            }
            guard ready else { continue }
            // This session has a single torrent, no web seeds and no filters.
            // Every visible peer patch must carry the matching sidebar values.
            let peers = store.state.peers
            precondition(transfer.peerCount == peers.count)
            precondition(abs(transfer.downloadRate - peers.reduce(0.0) { $0 + $1.downloadRate }) < 1)
            precondition(abs(transfer.uploadRate - peers.reduce(0.0) { $0 + $1.uploadRate }) < 1)
            for peer in store.state.peers where seen.insert(peer.transport).inserted {
                report("STORE TRANSPORT " + peer.transport)
            }
            if !verified && transfer.progress == 1 && transfer.state == "seeding" {
                verified = true
                report("STORE VERIFIED")
            }
        }
        await withCheckedContinuation { done in store.shutdown { done.resume() } }
        if !verified || !files.fileExists(atPath: "shutdown") { exit(1) }
    }
}
