// Drive the generated Peers store and its normal notifications without
// opening the application. loopback_holepunch.py owns the private session.
import Foundation

@main
struct PeerStoreProbe {
    static func report(_ value: String) {
        FileHandle.standardOutput.write(Data((value + "\n").utf8))
    }

    @MainActor static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        let files = FileManager.default
        guard let home = env["HOME"], home == files.currentDirectoryPath,
              URL(fileURLWithPath: home).lastPathComponent.hasPrefix("cps-holepunch-"),
              let bridge = env["GUI_BRIDGE_DYLIB"], files.fileExists(atPath: bridge),
              files.fileExists(atPath: "Library/Application Support/CpsTorrent/session.json"),
              files.fileExists(atPath: "loopback-only.txt") else {
            report("Expected the disposable loopback test session")
            exit(2)
        }
        let store = GUIStore()
        store.send(.startPoll)
        var selected = false, started = false, complete = false, disabled = false
        var labels = [String: String]()
        var checked = false, synchronizedUpload = false
        let deadline = ContinuousClock.now.advanced(by: .seconds(300))
        while !files.fileExists(atPath: "shutdown") && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            guard let transfer = store.state.torrents.first else { continue }
            if !selected {
                precondition(store.state.torrents.count == 1 && transfer.name == "Direct relay transfer.bin")
                store.send(.selectTorrent(torrentId: transfer.id))
                store.send(.setDetailTab(tab: 2))
                selected = true
            }
            if !started && transfer.state == "downloading" && !transfer.openingSource {
                started = true
                report("STORE ready")
            }
            if !transfer.errorText.isEmpty { report("Transfer error \(transfer.errorText)"); break }
            if !disabled && files.fileExists(atPath: "disable-incoming") {
                precondition(store.state.incomingPeersEnabled && !store.state.portMappingEnabled)
                store.state.incomingPeersEnabled = false
                store.send(.saveSettings)
                // This profile is explicitly bound to loopback. Router
                // discovery remains off while local sockets are inspected.
                store.send(.checkRouter)
                disabled = true
                report("STORE saved incoming off")
            }
            if disabled && !checked && store.state.routerCheck.contains("TCP off") {
                checked = true
                report("STORE sockets " + store.state.routerCheck.replacingOccurrences(of: "\n", with: " "))
            }
            let peers = store.state.peers
            if started {
                let upload = peers.reduce(0.0) { $0 + $1.uploadRate }
                precondition(transfer.peerCount == peers.count)
                precondition(abs(transfer.downloadRate - peers.reduce(0.0) { $0 + $1.downloadRate }) < 1)
                precondition(abs(transfer.uploadRate - upload) < 1)
                if upload > 0 && !synchronizedUpload {
                    synchronizedUpload = true
                    report("STORE synchronized upload")
                }
            }
            for peer in peers {
                guard labels[peer.transport] != peer.connectionID + peer.sourceLabel else { continue }
                precondition(peer.inbound && !peer.connectionID.isEmpty)
                labels[peer.transport] = peer.connectionID + peer.sourceLabel
                report("ROW \(peer.transport) \(peer.connectionID) \(peer.sourceLabel)")
            }
            if !complete && transfer.progress == 1 && transfer.protocolHolepunchSuccesses == 1 {
                complete = true
                report("STORE verified")
            }
        }
        await withCheckedContinuation { done in store.shutdown { done.resume() } }
        if !complete { exit(1) }
    }
}
