import Combine
import SwiftUI

/// A sheet owns at most one outstanding command. Its identifier stays bound
/// to the original torrent and connection even if the table is reordered.
@MainActor
final class ConnectionSession: ObservableObject {
    @Published private(set) var busy = false
    @Published var error = ""
    private var active = ""
    private var subscription: AnyCancellable?
    private var timer: Task<Void, Never>?

    func cancel() {
        active = ""
        subscription = nil
        timer?.cancel()
        timer = nil
        busy = false
    }

    nonisolated static func encode(token: String, operation: String, id: Int,
                                   data: [String: Any]) throws -> String {
        let request: [String: Any] = ["token": token, "operation": operation, "id": id, "data": data]
        guard JSONSerialization.isValidJSONObject(request) else { throw CocoaError(.coderInvalidValue) }
        let bytes = try JSONSerialization.data(withJSONObject: request, options: [.withoutEscapingSlashes])
        guard bytes.count <= 2 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        return String(decoding: bytes, as: UTF8.self)
    }

    nonisolated static func reply(in packet: Data, token: String) -> [String: Any]? {
        guard !token.isEmpty, let replies = try? JSONSerialization.jsonObject(with: packet) as? [[String: Any]]
        else { return nil }
        return replies.first { $0["token"] as? String == token }
    }

    func request(_ store: GUIStore, _ operation: String, id: Int = -1, data: [String: Any] = [:],
                 success: @escaping @MainActor ([String: Any]) -> Void = { _ in }) {
        guard !busy else { return }
        let token = UUID().uuidString
        let payload: String
        do {
            payload = try Self.encode(token: token, operation: operation, id: id, data: data)
        } catch {
            self.error = "Check your entries and try again. A request can contain up to 2 MiB."
            return
        }
        active = token
        busy = true
        error = ""
        // Some commands complete synchronously. Install the receiver first
        // and defer UI changes until the generated bridge finishes dispatch.
        subscription = store.connectionRepliesEvents.sink { [weak self] packet in
            Task { @MainActor [weak self] in
                guard let self, self.active == token,
                      let reply = Self.reply(in: packet, token: token) else { return }
                self.cancel()
                let issue = reply["error"] as? String ?? "Could not read the connection reply."
                if !issue.isEmpty {
                    self.error = issue
                    return
                }
                success(reply["data"] as? [String: Any] ?? [:])
            }
        }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(operation == "apply-profile" ? 120 : 15)) }
            catch { return }
            guard let self, self.active == token else { return }
            self.cancel()
            self.error = "The client hasn’t replied. Check the current settings before retrying."
        }
        store.send(.connectionCommand(request: payload))
    }
}

/// A blank line separates tracker tiers. Preserve the order and escaped
/// query strings exactly. The engine validates URLs and duplicate entries.
enum TrackerTiers {
    static func canonicalScheme(_ url: String) -> String {
        // The engine expects lowercase schemes. Never reserialize passkeys
        // or percent escapes in the remainder of an owner's tracker URL.
        guard let colon = url.firstIndex(of: ":") else { return url }
        return url[..<colon].lowercased() + url[colon...]
    }

    static func text(_ tiers: [[String]]) -> String {
        tiers.map { $0.joined(separator: "\n") }.joined(separator: "\n\n")
    }

    static func parse(_ text: String) -> [[String]] {
        var tiers = [[String]]()
        var tier = [String]()
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let item = line.trimmingCharacters(in: .whitespaces)
            if !item.isEmpty { tier.append(canonicalScheme(item)) }
            else if !tier.isEmpty { tiers.append(tier); tier = [] }
        }
        if !tier.isEmpty { tiers.append(tier) }
        return tiers
    }
}

struct ConnectionOptions {
    var useDefaults: Bool
    let defaultsSummary: String
    var limit: String
    var target: String
    private let savedTarget: Int
    var shareMode: Bool
    var superSeeding: Bool
    var trackerExchange: Bool
    var bans: [String]
    let editable: Bool
    let running: Bool
    let privateTorrent: Bool
    let tiers: [[String]]
    let original: [[String]]
    let overrideTrackers: Bool

    init(_ data: [String: Any]) {
        useDefaults = data["useDefaults"] as? Bool ?? false
        let defaults = data["defaults"] as? [String: Any] ?? [:]
        var modes = [String]()
        if defaults["superSeeding"] as? Bool == true { modes.append("Initial seeding") }
        if defaults["shareMode"] as? Bool == true {
            modes.append("Share mode (\(defaults["shareTarget"] as? Int ?? 3)×)")
        }
        if defaults["trackerExchange"] as? Bool == true && data["privateTorrent"] as? Bool != true {
            modes.append("Tracker exchange")
        }
        defaultsSummary = modes.isEmpty
            ? "Initial seeding, share mode and tracker exchange are off."
            : "Enabled by default · " + modes.joined(separator: " · ")
        let maximum = data["connectionLimit"] as? Int ?? 0
        let ratio = data["shareTarget"] as? Int ?? 0
        limit = maximum > 0 ? String(maximum) : ""
        savedTarget = (2...10000).contains(ratio) ? ratio : 3
        target = String(savedTarget)
        shareMode = data["shareMode"] as? Bool ?? false
        superSeeding = data["superSeeding"] as? Bool ?? false
        privateTorrent = data["privateTorrent"] as? Bool ?? false
        trackerExchange = !privateTorrent && data["trackerExchange"] as? Bool == true
        bans = data["bans"] as? [String] ?? []
        editable = data["editable"] as? Bool ?? false
        running = data["running"] as? Bool ?? false
        tiers = data["tiers"] as? [[String]] ?? []
        original = data["original"] as? [[String]] ?? []
        overrideTrackers = data["overrideTrackers"] as? Bool ?? false
    }

    private var maximum: Int? {
        let value = limit.trimmingCharacters(in: .whitespaces)
        guard let number = Int(value.isEmpty ? "0" : value), (0...Int(Int32.max)).contains(number)
            else { return nil }
        return number
    }

    private var ratio: Int? {
        if let number = Int(target.trimmingCharacters(in: .whitespaces)), (2...10000).contains(number) {
            return number
        }
        return shareMode ? nil : savedTarget
    }

    var issue: String? {
        if maximum == nil { return "Enter a whole number from 0 to 2,147,483,647 or leave the limit blank." }
        if !useDefaults && ratio == nil { return "Enter a whole number from 2 to 10,000 for the target upload ratio." }
        return nil
    }

    var settings: [String: Any]? {
        guard let maximum else { return nil }
        if useDefaults { return ["connectionLimit": maximum, "useDefaults": true] }
        guard let ratio else { return nil }
        return ["connectionLimit": maximum, "useDefaults": false, "shareTarget": ratio, "shareMode": shareMode,
                "superSeeding": superSeeding, "trackerExchange": trackerExchange]
    }
}
