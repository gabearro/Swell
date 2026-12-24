// Exercise the generated termination delegate and the release bridge together.
// The Python driver provides the disposable library and starts a fresh process
// for each check. Termination must also work inside a main-queue callback.
import AppKit
import SwiftUI

private func mark(_ phase: String) {
    let line = "QUIT \(phase) \(DispatchTime.now().uptimeNanoseconds)\n"
    FileHandle.standardOutput.write(Data(line.utf8))
}

@MainActor private final class QuitProbe: NSObject {
    let delegate = GUILifecycleDelegate()
    let store = GUIStore()
    let controls = TorrentLibraryControls()
    let location = TorrentLocationFlow()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)

    func run(count: Int, replay: Bool) {
        let app = NSApplication.shared
        app.delegate = delegate
        app.finishLaunching()
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        let root = Component_TorrentBrowser(store: store, isDark: false)
            .environmentObject(controls).environmentObject(location)
        window.contentView = NSHostingView(rootView: root)
        location.anchor = window.contentView
        window.orderBack(nil)
        NotificationCenter.default.addObserver(self, selector: #selector(terminating(_:)),
            name: NSApplication.willTerminateNotification, object: app)
        GUILifecycleDelegate.onShutdown = { [self] done in
            precondition(app.isHidden && !window.isVisible)
            mark("hidden")
            store.shutdown {
                mark("joined")
                done()
            }
        }
        store.send(.startPoll)
        check(count: count, replay: replay)
        app.run()
    }

    @objc func terminating(_ notification: Notification) { mark("terminating") }

    func check(count: Int, replay: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
            let rows = store.state.torrents
            guard rows.count == count, rows.allSatisfy({ !$0.openingSource && $0.state == "seeding" }) else {
                check(count: count, replay: replay)
                return
            }
            precondition(!store.state.portMappingEnabled && !store.state.dhtEnabled &&
                         !store.state.incomingPeersEnabled)
            if let first = rows.first {
                if replay {
                    precondition(first.uploadLimit == 338 && rows.dropFirst().allSatisfy { $0.uploadLimit == 0 })
                } else {
                    // Change selection behind the panel and quit without a final poll.
                    store.send(.selectTorrent(torrentId: first.id))
                    let editor = TransferLimitsPanel.editor([first], store: store, controls: controls, parent: window)
                    editor.panel.alphaValue = 0
                    editor.panel.ignoresMouseEvents = true
                    editor.panel.level = window.level
                    editor.panel.orderBack(nil)
                    store.send(.selectTorrent(torrentId: rows.last!.id))
                    precondition(editor.apply("{\"uploadLimit\":338}"))
                    precondition(!editor.panel.isVisible && controls.limitPanels.isEmpty)
                }
            }
            mark("request")
            NSApp.terminate(self)
        }
    }
}

@main struct QuitStoreProbe {
    @MainActor static func main() {
        let env = ProcessInfo.processInfo.environment
        let files = FileManager.default
        guard CommandLine.arguments.count == 3, let count = Int(CommandLine.arguments[1]),
              let home = env["HOME"], home == files.currentDirectoryPath, home == env["CFFIXED_USER_HOME"],
              URL(fileURLWithPath: home).lastPathComponent.hasPrefix("cps-quit-"),
              let bridge = env["GUI_BRIDGE_DYLIB"], files.fileExists(atPath: bridge),
              files.fileExists(atPath: "Library/Application Support/CpsTorrent/session.json"),
              files.fileExists(atPath: "loopback-only.txt") else { exit(2) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        QuitProbe().run(count: count, replay: CommandLine.arguments[2] == "restore")
    }
}
