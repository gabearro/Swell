import AppKit
import SwiftUI

/// Run only in the throwaway bundle created by run_swell_update_tests.sh.
@main struct SwellUpdateTests {
    @MainActor static func main() {
        let env = ProcessInfo.processInfo.environment
        guard let id = Bundle.main.bundleIdentifier, id.hasPrefix("local.swell.updateprobe."),
              id == env["SWELL_PROBE_ID"], let home = env["CFFIXED_USER_HOME"], home == env["HOME"],
              SwellBuild.current.supportsUpdates else { fatalError("Missing isolated update fixture") }
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: "SUEnableAutomaticChecks")
        let lastCheck = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) - 180)
        defaults.set(lastCheck, forKey: "SULastCheckTime")
        defer { defaults.removePersistentDomain(forName: id) }

        // SwiftUI can construct the menu before the library first appears.
        let updates = SwellUpdates.shared
        let menu: NSMenu?
        if #available(macOS 14.4, *) {
            menu = NSHostingMenu(rootView: SwellUpdateButton())
        } else {
            menu = nil
        }
        func checkMenu(enabled: Bool) {
            guard let menu else { return }
            menu.update()
            menu.delegate?.menuNeedsUpdate?(menu)
            precondition(menu.item(withTitle: "Check for Updates…")?.isEnabled == enabled)
        }
        func expect(_ condition: @autoclosure () -> Bool, line: UInt = #line) {
            let deadline = Date(timeIntervalSinceNow: 2)
            while !condition() && Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            precondition(condition(), "Update state did not settle at line \(line)")
        }

        checkMenu(enabled: false)
        updates.start()
        updates.start()
        expect(updates.canCheck)
        checkMenu(enabled: true)
        let host = NSHostingView(rootView: Form { SwellUpdateSettings() }.formStyle(.grouped))
        host.frame = NSRect(x: 0, y: 0, width: 610, height: 360)
        host.layoutSubtreeIfNeeded()
        precondition(!updates.automaticChecks && !updates.allowsDownloads)
        precondition(!defaults.bool(forKey: "SUEnableAutomaticChecks"))

        updates.setChecks(true)
        _ = RunLoop.main.run(mode: .eventTracking, before: Date(timeIntervalSinceNow: 0.02))
        precondition(!updates.automaticChecks, "Avoid rebuilding a tracked menu")
        expect(updates.automaticChecks && updates.allowsDownloads && updates.automaticDownloads)
        updates.setDownloads(false)
        expect(!updates.automaticDownloads)
        updates.setChecks(false)
        expect(!updates.automaticChecks && !updates.allowsDownloads)
        updates.setDownloads(true) // disabled while checks are off
        updates.start()
        updates.setChecks(true)
        expect(updates.automaticChecks && updates.allowsDownloads)
        precondition(!updates.automaticDownloads, "Preserve the previous choice")
        updates.setDownloads(true)
        expect(updates.automaticDownloads)
        updates.setChecks(false)
        expect(!updates.automaticChecks && !updates.allowsDownloads)
        precondition(defaults.object(forKey: "SULastCheckTime") as? Date == lastCheck)
        print("PASS: Sparkle starts once, validates the menu and preserves update preferences")
    }
}
