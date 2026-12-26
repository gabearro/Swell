import AppKit
import Combine
import SwiftUI
#if canImport(Sparkle)
import Sparkle
#endif

struct SwellBuild {
    static let current = SwellBuild(bundleURL: Bundle.main.bundleURL, info: Bundle.main.infoDictionary ?? [:])
    static let releases = URL(string: "https://github.com/gabearro/Swell/releases")!

    let title, detail: String
    let hasReleaseFeed: Bool

    init(bundleURL: URL, info: [String: Any]) {
        func value(_ key: String) -> String {
            (info[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let version = value("CFBundleShortVersionString")
        let build = value("CFBundleVersion")
        let revision = value("CPSBuildCommit")
        title = version.isEmpty ? "Swell" : "Swell \(version)"
        let number = build.isEmpty ? "Development build" : "Build \(build)"
        detail = revision.isEmpty ? number : "\(number) · \(revision.prefix(8))"

        // Only packaged releases opt into replacement. Linking Sparkle into a
        // test host, a preview, or a local development build is not sufficient.
        let feed = URL(string: value("SUFeedURL"))
        hasReleaseFeed = bundleURL.pathExtension == "app" && !revision.isEmpty &&
            feed?.scheme == "https" && feed?.host?.isEmpty == false &&
            !value("SUPublicEDKey").isEmpty && info["SURequireSignedFeed"] as? Bool == true &&
            info["SUVerifyUpdateBeforeExtraction"] as? Bool == true &&
            info["SURequireFeedBundleIdentifier"] as? Bool == true
    }

    var supportsUpdates: Bool {
        #if canImport(Sparkle)
        hasReleaseFeed
        #else
        false
        #endif
    }
}

/// One updater per process. Sparkle owns the schedule, user preferences,
/// update dialogs and installation on quit. A background download never
/// asks the torrent engine to stop or bypasses its normal shutdown.
@MainActor
final class SwellUpdates: ObservableObject {
    static let shared = SwellUpdates()
    private init() {}

    #if canImport(Sparkle)
    private var controller: SPUStandardUpdaterController?
    @Published private(set) var canCheck = false
    @Published private(set) var automaticChecks = false
    @Published private(set) var automaticDownloads = false
    @Published private(set) var allowsDownloads = false

    func start() {
        guard controller == nil, SwellBuild.current.supportsUpdates,
              ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil,
                                                      userDriverDelegate: nil)
        self.controller = controller
        let updater = controller.updater
        // Deliver in the default run loop mode, outside AppKit menu tracking.
        updater.publisher(for: \.canCheckForUpdates).removeDuplicates()
            .receive(on: RunLoop.main).assign(to: &$canCheck)
        updater.publisher(for: \.automaticallyChecksForUpdates).removeDuplicates()
            .receive(on: RunLoop.main).assign(to: &$automaticChecks)
        updater.publisher(for: \.automaticallyDownloadsUpdates).removeDuplicates()
            .receive(on: RunLoop.main).assign(to: &$automaticDownloads)
        updater.publisher(for: \.allowsAutomaticUpdates).removeDuplicates()
            .receive(on: RunLoop.main).assign(to: &$allowsDownloads)
    }

    func check() {
        guard let controller, controller.updater.canCheckForUpdates else { return }
        controller.checkForUpdates(nil)
    }

    func setChecks(_ enabled: Bool) {
        controller?.updater.automaticallyChecksForUpdates = enabled
    }

    func setDownloads(_ enabled: Bool) {
        guard let updater = controller?.updater, updater.allowsAutomaticUpdates else { return }
        updater.automaticallyDownloadsUpdates = enabled
    }
    #endif
}

struct SwellUpdateButton: View {
    @ObservedObject private var updates = SwellUpdates.shared

    var body: some View {
        #if canImport(Sparkle)
        if SwellBuild.current.supportsUpdates {
            Button("Check for Updates…") { updates.check() }.disabled(!updates.canCheck)
        } else {
            releases
        }
        #else
        releases
        #endif
    }

    private var releases: some View {
        Button("View GitHub Releases…") { NSWorkspace.shared.open(SwellBuild.releases) }
    }
}

struct SwellUpdateSettings: View {
    @ObservedObject private var updates = SwellUpdates.shared

    var body: some View {
        Section {
            LabeledContent {
                SwellUpdateButton()
            } label: {
                Text(SwellBuild.current.title)
                Text(SwellBuild.current.detail).monospacedDigit().textSelection(.enabled)
            }
            #if canImport(Sparkle)
            if SwellBuild.current.supportsUpdates {
                Toggle("Automatically check for updates", isOn: Binding(
                    get: { updates.automaticChecks }, set: { updates.setChecks($0) }))
                Toggle("Download and install updates automatically", isOn: Binding(
                    get: { updates.allowsDownloads && updates.automaticDownloads },
                    set: { updates.setDownloads($0) }))
                    .disabled(!updates.allowsDownloads)
            }
            #endif
        } header: {
            Text("Software Update")
        } footer: {
            if SwellBuild.current.supportsUpdates {
                Text("Automatic updates install when you quit Swell. Changes here apply immediately.")
            } else {
                Text("This build requires manual updates. Download the latest release from GitHub.")
            }
        }
        .toggleStyle(.switch)
    }
}
