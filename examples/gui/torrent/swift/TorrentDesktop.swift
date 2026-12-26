import AppKit
import Combine
import SwiftUI
import UserNotifications

/// A window can be fully occluded while the transfer reactor still has
/// peer deadlines. Keep a single activity for the library across window
/// closures, without preventing either display or system sleep.
@MainActor
final class TransferActivityLease {
    private(set) var token: NSObjectProtocol?

    func update(_ transfers: [Torrent]) {
        let needed = transfers.contains { row in
            switch row.state {
            case "checking", "moving", "downloading":
                return true
            case "seeding", "selected", "idle":
                // A partial selection can still upload verified pieces.
                return row.peerCount > 0 || row.uploadRate > 0
            default:
                return false
            }
        }
        if needed && token == nil {
            token = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Transferring or checking torrent files")
        } else if !needed {
            end()
        }
    }

    func end() {
        guard let token else { return }
        ProcessInfo.processInfo.endActivity(token)
        self.token = nil
    }
}

/// Keep notification transitions independent of transient UI selection, search,
/// and initial library restoration. Coalesce one disconnect across all rows.
struct TransferAlerts {
    struct Alert: Equatable {
        let title, message: String
    }
    private struct Prior {
        let state: String
        let complete: Bool
    }
    private var rows = [Int: Prior]()
    private var drives = Set<String>()

    mutating func update(_ transfers: [Torrent]) -> [Alert] {
        var notices = [Alert]()
        var next = [Int: Prior](minimumCapacity: transfers.count)
        var waiting = Set<String>()
        var notified = drives
        for item in transfers {
            // A completed selection may still be opening, checking or
            // waiting for its drive when it first appears after a restart.
            let selected = item.wantedBytes > 0 && item.wantedRemaining == 0 &&
                (item.wantedProgress >= 1 || item.state == "paused")
            let complete = item.progress >= 1 || item.state == "selected" || item.state == "seeding" || selected
            let prior = rows[item.id]
            // Progress may reach 100% in a sample just before the completion
            // event. Hold that edge until the final state is published.
            let active = item.state == "checking" || item.state == "downloading"
            let settled = complete && (!active || prior?.complete != false)
            next[item.id] = Prior(state: item.state, complete: settled)
            if item.state == "waiting" {
                let path = TorrentDrive.root(item.downloadDir)
                waiting.insert(path)
                guard prior != nil, notified.insert(path).inserted else { continue }
                notices.append(Alert(title: "Drive unavailable",
                    message: "Reconnect \(URL(fileURLWithPath: path).lastPathComponent) to resume transfers."))
                continue
            }
            guard let prior else { continue }
            if item.state == "error" && prior.state != "error" {
                notices.append(Alert(title: "Transfer stopped",
                                     message: "\(item.name) · Open Swell for details."))
            } else if item.seedSource.isEmpty && settled && !prior.complete &&
                        ["downloading", "checking"].contains(prior.state) &&
                        ["selected", "seeding", "paused"].contains(item.state) {
                notices.append(Alert(title: item.progress >= 1 ? "Download complete" : "Selected files complete",
                                     message: item.name))
            }
        }
        rows = next
        drives = waiting
        return notices
    }
}

/// A single owner for all window-independent tasks. Closing and reopening
/// the main window never attaches a second set of observers or feed jobs.
@MainActor
final class TorrentDesktop: NSObject, ObservableObject {
    static let shared = TorrentDesktop()
    static let menuKey = "TorrentMenuBar"
    static let notificationsKey = "TorrentNotifications"
    @Published private(set) var menuEnabled = UserDefaults.standard.bool(forKey: menuKey)
    @Published private(set) var notificationsEnabled = UserDefaults.standard.bool(forKey: notificationsKey)
    @Published private(set) var requesting = false
    @Published private(set) var problem = ""
    private weak var store: GUIStore?
    private var showWindow: (() -> Void)?
    private var subscriptions = Set<AnyCancellable>()
    private var item: NSStatusItem?
    private var alerts = TransferAlerts()
    private let activity = TransferActivityLease()

    func start(_ store: GUIStore, openWindow: @escaping () -> Void) {
        showWindow = openWindow
        guard self.store !== store else { return }
        self.store = store
        #if canImport(Sparkle)
        SwellUpdates.shared.start()
        #endif
        subscriptions.removeAll()
        alerts = TransferAlerts()
        updateMenuBar()
        store.$state
            .map(\.torrents)
            .removeDuplicates(by: LibraryIndex.sharesStorage)
            .sink { [weak self] in self?.activity.update($0) }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.activity.end() }
            .store(in: &subscriptions)
        store.$state
            .map { ($0.statusDownRate, $0.statusUpRate) }
            .removeDuplicates(by: ==)
            .sink { [weak self] rates in self?.refreshRates(rates.0, rates.1) }
            .store(in: &subscriptions)
        store.$state
            .map(\.torrents)
            .filter { [weak self] _ in self?.notificationsEnabled == true }
            .removeDuplicates(by: LibraryIndex.sharesStorage)
            .sink { [weak self] torrents in
                guard let self else { return }
                for notice in self.alerts.update(torrents) {
                    self.post(notice.title, notice.message)
                }
            }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .torrentDriveWarning)
            .sink { [weak self] event in
                guard let title = event.userInfo?["title"] as? String,
                      let text = event.userInfo?["message"] as? String else { return }
                self?.post(title, text)
            }.store(in: &subscriptions)
        TorrentDriveMonitor.shared.start(store)
        TorrentSources.shared.start(store: store)
    }

    func setMenuEnabled(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: Self.menuKey)
        menuEnabled = value
        updateMenuBar()
    }

    func setNotificationsEnabled(_ value: Bool) {
        problem = ""
        guard value else {
            notificationsEnabled = false
            UserDefaults.standard.set(false, forKey: Self.notificationsKey)
            alerts = TransferAlerts()
            return
        }
        guard !requesting else { return }
        requesting = true
        Task {
            defer { requesting = false }
            do {
                let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                if allowed {
                    _ = alerts.update(store?.state.torrents ?? [])
                    notificationsEnabled = true
                    UserDefaults.standard.set(true, forKey: Self.notificationsKey)
                } else {
                    problem = "Allow notifications for Swell in System Settings, then try again."
                }
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func post(_ title: String, _ text: String) {
        guard notificationsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    private func refreshRates(_ down: Double, _ up: Double) {
        guard let button = item?.button else { return }
        let rate = down > 0 ? " " + formatRate(down) : ""
        if button.title != rate { button.title = rate }
        button.toolTip = "Swell · ↓ \(formatRate(down)) · ↑ \(formatRate(up))"
    }

    private func updateMenuBar() {
        guard menuEnabled else {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        guard item == nil else { return }
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let icon = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "Swell")
        icon?.isTemplate = true
        status.button?.image = icon
        status.button?.imagePosition = .imageLeading
        status.button?.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        let menu = NSMenu(title: "Swell")
        menu.autoenablesItems = false
        menu.delegate = self
        menuNeedsUpdate(menu)
        status.menu = menu
        item = status
        if let store { refreshRates(store.state.statusDownRate, store.state.statusUpRate) }
    }

    @objc private func openMain() {
        showWindow?()
        NSApp.activate()
    }
    @objc private func pause() { store?.send(.pauseAll) }
    @objc private func resume() { store?.send(.resumeAll) }
    @objc private func quit() { NSApp.terminate(nil) }
}

extension TorrentDesktop: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let state = store?.state else { return }
        menu.removeAllItems()
        func add(_ title: String, _ selector: Selector? = nil, enabled: Bool = true) {
            let entry = menu.addItem(withTitle: title, action: selector, keyEquivalent: "")
            entry.target = self
            entry.isEnabled = selector != nil && enabled
        }
        let downloads = state.torrents.filter { $0.state == "downloading" }.count
        let seeding = state.torrents.filter { $0.state == "seeding" }.count
        add("Show Swell", #selector(openMain))
        add("\(downloads) downloading · \(seeding) seeding")
        add("↓ \(formatRate(state.statusDownRate))   ↑ \(formatRate(state.statusUpRate))")
        if !state.activeSchedule.isEmpty { add("Schedule · \(state.activeSchedule)") }
        menu.addItem(.separator())
        add("Pause All", #selector(pause), enabled: state.torrents.contains(where: \.canPause))
        add("Resume All", #selector(resume), enabled: state.torrents.contains { $0.state == "paused" && !$0.transitionPending })
        menu.addItem(.separator())
        add("Quit Swell", #selector(quit))
    }
}

struct TorrentDesktopHosting: ViewModifier {
    let store: GUIStore
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear {
            let open = openWindow
            TorrentDesktop.shared.start(store) { open(id: "main") }
        }
    }
}

struct TorrentDesktopSettings: View {
    let store: GUIStore
    @ObservedObject private var desktop = TorrentDesktop.shared

    var body: some View {
        Section {
            // Swift 6.3.3 crashes in IRGen when converting the main-actor
            // methods directly to Binding<Bool> setters. Keep them inline.
            Toggle("Keep transfers running when the window closes",
                   isOn: Binding(get: { desktop.menuEnabled },
                                 set: { desktop.setMenuEnabled($0) }))
                .accessibilityHint("Shows Swell in the menu bar.")
            Toggle("Show notifications for completed downloads, failures and drive issues",
                   isOn: Binding(get: { desktop.notificationsEnabled },
                                 set: { desktop.setNotificationsEnabled($0) }))
                .disabled(desktop.requesting)
            if !desktop.problem.isEmpty {
                Label(desktop.problem, systemImage: "exclamationmark.triangle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            LabeledContent("Automatic imports") {
                TorrentSourcesButton(store: store)
            }
        } header: {
            Text("Background and notifications")
        } footer: {
            Text("Background transfers add Swell to the menu bar. Changes here apply immediately.")
        }
        .toggleStyle(.switch)
    }
}
