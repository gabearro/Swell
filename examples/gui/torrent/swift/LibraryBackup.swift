import AppKit
import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import Security
import SwiftUI
import UniformTypeIdentifiers

/// Only portable view choices are read from defaults. Never serialize the
/// whole preferences domain, watch folders, search history or remote keys.
struct BackupViewSettings: Codable {
    let table, compact, reversed: Bool
    let order: String
    let rules, collections: Data
    // Older backups contain neither choice. Do not copy saved queries,
    // notification permissions or the index itself.
    let search: SearchDefaults?
    // Never archive another Mac’s player path or file associations.
    let videoPlayer: SwellVideoPlayer?

    @MainActor init(defaults: UserDefaults) throws {
        table = defaults.bool(forKey: "library.tableLayout")
        compact = defaults.bool(forKey: "library.compactRows")
        search = SearchDefaults(defaults)
        videoPlayer = SwellVideoPlayer.selected(in: defaults)
        let sort = defaults.dictionary(forKey: "library.sort")
        reversed = sort?["reversed"] as? Bool ?? false
        order = sort?["order"] as? String ?? LibraryOrder.queue.rawValue
        var groups = LibraryRule.load(defaults)
        var filters = SmartCollection.load(defaults)
        let home = NSHomeDirectory()
        for i in groups.indices where groups[i].field == .folder {
            groups[i].pattern = BackupArchive.portableFolder(groups[i].pattern, home: home)
        }
        for i in filters.indices {
            filters[i].folder = BackupArchive.portableFolder(filters[i].folder, home: home)
        }
        rules = try JSONEncoder().encode(groups)
        collections = try JSONEncoder().encode(filters)
        _ = try validated()
    }

    func validated() throws -> (LibraryOrder, [LibraryRule], [SmartCollection]) {
        guard rules.count + collections.count <= (2 << 20), let sort = LibraryOrder(rawValue: order),
              let groups = try? JSONDecoder().decode([LibraryRule].self, from: rules),
              groups.count <= 4096, groups.allSatisfy({ $0.normalized != nil }),
              Set(groups.map(\.id)).count == groups.count,
              let filters = SmartCollection.decode(collections) else { throw BackupArchive.Failure.invalid }
        return (sort, groups.compactMap(\.normalized), filters)
    }

    @MainActor func apply(to controls: TorrentLibraryControls, defaults: UserDefaults) throws {
        let (sort, groups, filters) = try validated()
        controls.tableLayout = table
        controls.compactRows = compact
        controls.sort(by: sort, reversed: reversed)
        controls.setRules(groups)
        controls.setSmartCollections(filters)
        search?.apply(changesFrom: SearchDefaults(defaults), to: defaults)
        if let videoPlayer { defaults.set(videoPlayer.rawValue, forKey: SwellVideoPlayer.key) }
    }
}

/// A versioned, length-prefixed stream. The manifest determines the exact
/// sequence of attachments. Each record authenticates its role and the
/// header, so truncated, reordered or appended records cannot be imported.
/// Memory is bounded by the current record, independent of total file size.
enum BackupArchive {
    enum Failure: Error, LocalizedError {
        case invalid, password, limit, missing, changed, destination, pending

        var errorDescription: String? {
            switch self {
            case .invalid: "This backup is incomplete or uses an unsupported format."
            case .password: "The passphrase is incorrect or the backup has changed."
            case .limit: "Keep backups under 1 GiB, with up to 64 MiB per metadata file and 100,000 transfers."
            case .missing: "An original torrent file is missing or unreadable. Reconnect its drive and try again."
            case .changed: "A torrent file or cached description has changed. Check the original source and try again."
            case .destination: "Choose an unused filename in a writable folder with enough space."
            case .pending: "Finish pending file changes and resolve any library save errors before trying again."
            }
        }
    }

    struct Staged: Sendable {
        let token: String
        let folder: URL
        let count: Int
    }

    private struct Manifest: Codable {
        let session: Data
        let preferences: Data
    }

    private struct Attachment {
        let file: URL
        let name: String
        let hash: String
        let cached: Bool
    }

    private static let magic = Data("SWELLBK\u{1}".utf8)
    private static let fileLimit = 64 << 20
    private static let manifestLimit = 68 << 20
    private static let totalLimit = 1 << 30

    static func token() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "") }

    private static func check(_ progress: Progress?) throws {
        if progress?.isCancelled == true { throw CancellationError() }
        try Task.checkCancellation()
    }

    /// An interrupted export may leave its short-lived session snapshot. A
    /// crash during decryption can likewise leave an unconfirmed stage. Only
    /// retire old, owner-private work files with the exact generated names.
    /// Never traverse a symlink, an approved restore or a recovery folder.
    static func retireAbandonedWork(in root: URL, now: Date = Date()) {
        let files = FileManager.default
        let cutoff = Int(now.timeIntervalSince1970) - 86_400
        func owned(_ url: URL, directory: Bool = false, aged: Bool = false) -> Bool {
            var value = stat()
            return lstat(url.path, &value) == 0 && value.st_uid == geteuid() && value.st_mode & 0o077 == 0 &&
                value.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG) &&
                (directory || value.st_nlink == 1) && (!aged || value.st_mtimespec.tv_sec < cutoff)
        }
        var support = stat()
        guard lstat(root.path, &support) == 0, support.st_mode & S_IFMT == S_IFDIR,
              support.st_uid == geteuid(), !files.fileExists(atPath: root.appendingPathComponent(".restore-request").path),
              let entries = files.enumerator(at: root, includingPropertiesForKeys: [],
                                             options: [.skipsSubdirectoryDescendants]) else { return }
        for case let file as URL in entries {
            let name = file.lastPathComponent
            if name.hasPrefix(".backup-"), name.hasSuffix(".json"), name.utf8.count == 45,
               name.dropFirst(8).dropLast(5).allSatisfy(\.isHexDigit), owned(file, aged: true) {
                _ = unlink(file.path)
                continue
            }
            guard name.hasPrefix("Restored-"), name.utf8.count == 41,
                  name.dropFirst(9).allSatisfy(\.isHexDigit), owned(file, directory: true) else { continue }
            let marker = file.appendingPathComponent(".restore-stage")
            guard owned(marker, aged: true),
                  (try? read(marker, max: 32)) == Data(name.dropFirst(9).utf8),
                  let names = try? files.contentsOfDirectory(atPath: file.path),
                  !names.contains("Previous session.json"), !names.contains(".restore-ready") else { continue }
            for entry in names {
                let part = file.appendingPathComponent(entry)
                if entry == "Metadata", owned(part, directory: true) {
                    for child in (try? files.contentsOfDirectory(atPath: part.path)) ?? [] {
                        guard child.hasSuffix(".info") || child.hasSuffix(".sources") else { continue }
                        let hash = child.dropLast(child.hasSuffix(".info") ? 5 : 8)
                        let cache = part.appendingPathComponent(child)
                        if [40, 64].contains(hash.count),
                           hash.allSatisfy(\.isHexDigit), owned(cache) { _ = unlink(cache.path) }
                    }
                    _ = rmdir(part.path)
                } else if owned(part) && (["session.json", "preferences.json", "Previous preferences.json"].contains(entry) ||
                    (entry.hasSuffix(".torrent") && Int(entry.dropLast(8)) != nil)) {
                    _ = unlink(part.path)
                }
            }
            _ = unlink(marker.path)
            _ = rmdir(file.path)
        }
    }

    private static func deriveKey(_ phrase: String, salt: Data) throws -> SymmetricKey {
        let password = Array(phrase.precomposedStringWithCanonicalMapping.utf8CString)
        guard (2...1025).contains(password.count), salt.count == 16 else { throw Failure.password }
        var bytes = [UInt8](repeating: 0, count: 32)
        defer { _ = bytes.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        let status = salt.withUnsafeBytes { source in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.count - 1,
                                  source.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                  CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000, &bytes, 32)
        }
        guard status == kCCSuccess else { throw Failure.password }
        return SymmetricKey(data: bytes)
    }

    private static func readFile(_ url: URL, max: Int) throws -> FileHandle {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.missing }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_size > 0 else {
            try? file.close()
            throw Failure.invalid
        }
        guard s.st_size <= max else {
            try? file.close()
            throw Failure.limit
        }
        return file
    }

    private static func readExactly(_ file: FileHandle, size: Int) throws -> Data {
        guard size > 0 else { throw Failure.invalid }
        var result = Data(capacity: size)
        while result.count < size {
            try Task.checkCancellation()
            guard let part = try file.read(upToCount: min(size - result.count, 1 << 20)), !part.isEmpty else {
                throw Failure.invalid
            }
            result.append(part)
        }
        return result
    }

    static func read(_ url: URL, max: Int = 64 << 20) throws -> Data {
        let handle = try readFile(url, max: max)
        defer { try? handle.close() }
        var before = stat(), after = stat()
        guard fstat(handle.fileDescriptor, &before) == 0, before.st_size > 0, before.st_size <= max else {
            throw Failure.changed
        }
        let data = try readExactly(handle, size: Int(before.st_size))
        guard fstat(handle.fileDescriptor, &after) == 0, after.st_size == before.st_size,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else { throw Failure.changed }
        return data
    }

    private static func writeNew(_ url: URL, write: (FileHandle) throws -> Void) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw Failure.destination }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try write(handle)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    static func portableFolder(_ text: String, home: String) -> String {
        if text == home { return "~" }
        return text.hasPrefix(home + "/") ? "~" + text.dropFirst(home.count) : text
    }

    private static func hasSourceHints(_ url: URL, hash: String, magnet: String) -> Bool {
        guard let fields = URLComponents(string: magnet)?.queryItems,
              fields.contains(where: { $0.name.lowercased() == "xs" }),
              let data = try? read(url, max: 160 << 10),
              data.starts(with: "d4:hash\(hash.count):\(hash)".utf8) else { return false }
        for field in fields where field.name.lowercased() == "xs" {
            guard let source = field.value else { continue }
            let digest = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
            if data.range(of: Data("6:source64:\(digest)".utf8)) != nil { return true }
        }
        return false
    }

    /// No path provided by an archive is used for extraction. Rebuild the
    /// expected names from row ordinals and exact topics instead.
    private static func plan(session: Data, root: URL, home: String?) throws
        -> (data: Data, files: [Attachment], count: Int) {
        guard session.count <= fileLimit,
              var model = try JSONSerialization.jsonObject(with: session) as? [String: Any],
              var settings = model["settings"] as? [String: Any],
              var rows = model["torrents"] as? [[String: Any]] else { throw Failure.invalid }
        guard rows.count <= 100_000 else { throw Failure.limit }
        var items: [Attachment] = []
        if let home {
            for field in ["downloadDir", "completedDir", "incompleteDir"] {
                if let path = settings[field] as? String { settings[field] = portableFolder(path, home: home) }
            }
            if var network = settings["network"] as? [String: Any] {
                network.removeValue(forKey: "proxyPassword")
                for field in ["blocklistPath", "locationsPath"] {
                    if let path = network[field] as? String { network[field] = portableFolder(path, home: home) }
                }
                settings["network"] = network
            }
        }
        for index in rows.indices {
            let hash = (rows[index]["infoHash"] as? String ?? "").lowercased()
            guard hash.isEmpty || ([40, 64].contains(hash.utf8.count) &&
                  hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })) else {
                throw Failure.invalid
            }
            if let home {
                for field in ["downloadDir", "completionDir"] {
                    if let path = rows[index][field] as? String {
                        rows[index][field] = portableFolder(path, home: home)
                    }
                }
            }
            let seed = rows[index]["seedSource"] != nil
            let field = seed ? "seedTorrentPath" : "path"
            let path = rows[index][field] as? String ?? ""
            let magnet = rows[index]["magnetUri"] as? String ?? ""
            if magnet.isEmpty {
                let name = "\(index).torrent"
                guard !path.isEmpty, !path.utf8.contains(0), home != nil || path == name else { throw Failure.invalid }
                let file = home != nil ? URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                                       : root.appendingPathComponent(name)
                items.append(Attachment(file: file, name: name, hash: hash, cached: false))
                rows[index][field] = name
            } else {
                guard !seed, path.isEmpty, magnet.lowercased().hasPrefix("magnet:?") else { throw Failure.invalid }
                let name = "Metadata/\(hash).info"
                let file = root.appendingPathComponent(name)
                if home != nil {
                    rows[index]["backupInfo"] = !hash.isEmpty && FileManager.default.fileExists(atPath: file.path)
                }
                if rows[index]["backupInfo"] as? Bool == true {
                    guard !hash.isEmpty else { throw Failure.invalid }
                    items.append(Attachment(file: file, name: name, hash: hash, cached: true))
                    let hintsName = "Metadata/\(hash).sources"
                    let hints = root.appendingPathComponent(hintsName)
                    let isPrivate = rows[index]["private"] as? Bool == true
                    if home != nil {
                        rows[index]["backupSources"] = !isPrivate && hasSourceHints(hints, hash: hash, magnet: magnet)
                    }
                    if rows[index]["backupSources"] as? Bool == true {
                        guard !isPrivate else { throw Failure.invalid }
                        items.append(Attachment(file: hints, name: hintsName, hash: hash, cached: true))
                    }
                }
            }
        }
        model["settings"] = settings
        model["torrents"] = rows
        let data = try JSONSerialization.data(withJSONObject: model, options: [.withoutEscapingSlashes])
        guard data.count <= fileLimit else { throw Failure.limit }
        return (data, items, rows.count)
    }

    /// Locate the original bencoded info bytes. Hash the bytes directly,
    /// without normalizing order or decoding binary strings as text. Nim's
    /// metainfo parser checks the complete layout before publishing a restore.
    private static func verify(_ data: Data, attachment: Attachment) throws {
        if attachment.name.hasSuffix(".sources") {
            let hash = attachment.hash
            guard data.count <= 160 << 10, data.starts(with: "d4:hash\(hash.count):\(hash)".utf8),
                  data.last == 101 else { throw Failure.changed }
            return // Nim validates and sanitizes the public source hints.
        }
        let layerHeader = Data("CPS52\u{1}".utf8)
        let layered = attachment.cached && data.starts(with: layerHeader)
        var info: Range<Int>?
        if attachment.cached && !layered {
            info = 0..<data.count
        } else {
            var p = layered ? layerHeader.count : 0
            func bytes() throws -> Range<Int> {
                let start = p
                var length = 0
                while p < data.count && (48...57).contains(data[p]) {
                    length = length * 10 + Int(data[p] - 48)
                    guard length <= data.count, p - start < 9 else { throw Failure.changed }
                    p += 1
                }
                guard p > start, p < data.count, data[p] == 58, length < data.count - p else { throw Failure.changed }
                p += 1
                defer { p += length }
                return p..<(p + length)
            }
            func skip(_ depth: Int) throws {
                guard depth <= 128, p < data.count else { throw Failure.changed }
                switch data[p] {
                case 100, 108: // Dictionary or list.
                    p += 1
                    while p < data.count && data[p] != 101 { try skip(depth + 1) }
                    guard p < data.count else { throw Failure.changed }
                    p += 1
                case 105:
                    guard let end = data[p...].firstIndex(of: 101) else { throw Failure.changed }
                    p = end + 1
                default: _ = try bytes()
                }
            }
            guard p < data.count, data[p] == 100 else { throw Failure.changed }
            p += 1
            while p < data.count && data[p] != 101 {
                let key = try bytes()
                let start = p
                try skip(1)
                if data[key].elementsEqual("info".utf8) {
                    guard info == nil, data[start] == 100 else { throw Failure.changed }
                    info = start..<p
                }
            }
            guard p == data.count - 1 else { throw Failure.changed }
        }
        guard let info, !info.isEmpty else { throw Failure.changed }
        if attachment.hash.isEmpty { return }
        let digest = attachment.hash.count == 40
            ? Array(Insecure.SHA1.hash(data: data[info])) : Array(SHA256.hash(data: data[info]))
        guard digest.map({ String(format: "%02x", $0) }).joined() == attachment.hash else { throw Failure.changed }
    }

    @discardableResult
    static func export(session: Data, preferences: Data, root: URL, home: String, to url: URL,
                       phrase: String, progress: Progress? = nil) throws -> Int {
        try check(progress)
        let plan = try plan(session: session, root: root, home: home)
        progress?.totalUnitCount = Int64(plan.files.count) + 1
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let manifest = try encoder.encode(Manifest(session: plan.data, preferences: preferences))
        guard manifest.count <= manifestLimit else { throw Failure.limit }
        var salt = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt) == errSecSuccess else { throw Failure.password }
        let key = try deriveKey(phrase, salt: Data(salt))
        let header = magic + Data(salt)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".swell-\(token()).tmp")
        try writeNew(temporary) { file in
            var total = header.count
            func seal(_ data: Data, name: String) throws {
                try check(progress)
                guard let record = try AES.GCM.seal(data, using: key, authenticating: header + Data(name.utf8))
                    .combined else { throw Failure.invalid }
                total += 4 + record.count
                guard total <= totalLimit else { throw Failure.limit }
                var size = UInt32(record.count).bigEndian
                try withUnsafeBytes(of: &size) { try file.write(contentsOf: $0) }
                try file.write(contentsOf: record)
                progress?.completedUnitCount += 1
            }
            try file.write(contentsOf: header)
            try seal(manifest, name: "manifest")
            for item in plan.files {
                try check(progress)
                let data = try read(item.file)
                try verify(data, attachment: item)
                try seal(data, name: item.name)
            }
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        try check(progress)
        guard renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.destination }
        return plan.count
    }

    static func stage(_ url: URL, phrase: String, root: URL, previous: Data, progress: Progress? = nil) throws -> Staged {
        try check(progress)
        let input = try readFile(url, max: totalLimit)
        defer { try? input.close() }
        var total = 0
        func take(_ size: Int) throws -> Data {
            total += size
            guard total <= totalLimit else { throw Failure.invalid }
            return try readExactly(input, size: size)
        }
        let header = try take(magic.count + 16)
        guard header.starts(with: magic) else { throw Failure.invalid }
        let key = try deriveKey(phrase, salt: header.suffix(16))
        func unseal(_ name: String, limit: Int) throws -> Data {
            try check(progress)
            let size = try take(4).reduce(0) { $0 * 256 + Int($1) }
            guard size > 28, size <= limit + 28 else { throw Failure.invalid }
            let data = try take(size)
            do {
                return try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key,
                                        authenticating: header + Data(name.utf8))
            } catch { throw Failure.password }
        }
        let manifest = try PropertyListDecoder().decode(Manifest.self, from: unseal("manifest", limit: manifestLimit))
        let preferences = try JSONDecoder().decode(BackupViewSettings.self, from: manifest.preferences)
        _ = try preferences.validated()
        let token = token()
        let folder = root.appendingPathComponent("Restored-" + token, isDirectory: true)
        let plan = try plan(session: manifest.session, root: folder, home: nil)
        progress?.totalUnitCount = Int64(plan.files.count) + 1
        try check(progress)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              mkdir(folder.path, 0o700) == 0 else { throw Failure.destination }
        do {
            try writeNew(folder.appendingPathComponent(".restore-stage")) { try $0.write(contentsOf: Data(token.utf8)) }
            guard mkdir(folder.appendingPathComponent("Metadata").path, 0o700) == 0 else { throw Failure.destination }
            for item in plan.files {
                let data = try unseal(item.name, limit: fileLimit)
                try verify(data, attachment: item)
                try writeNew(item.file) { try $0.write(contentsOf: data) }
                progress?.completedUnitCount += 1
            }
            guard try input.read(upToCount: 1)?.isEmpty != false else { throw Failure.invalid }
            try writeNew(folder.appendingPathComponent("preferences.json")) {
                try $0.write(contentsOf: manifest.preferences)
            }
            try writeNew(folder.appendingPathComponent("Previous preferences.json")) {
                try $0.write(contentsOf: previous)
            }
            try writeNew(folder.appendingPathComponent("session.json")) { try $0.write(contentsOf: plan.data) }
            progress?.completedUnitCount += 1
            try check(progress)
            return Staged(token: token, folder: folder, count: plan.count)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}

@MainActor enum LibraryBackup {
    private static let root = URL.applicationSupportDirectory.appendingPathComponent("CpsTorrent", isDirectory: true)
    private static let fileType = UTType(filenameExtension: "swellbackup", conformingTo: .data) ?? .data
    private static var busy = false

    private static func message(_ title: String, _ detail: String, filename: String? = nil) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        if let filename {
            let name = NSTextField(labelWithString: filename.split(whereSeparator: \.isNewline).joined(separator: " "))
            name.lineBreakMode = .byTruncatingMiddle
            name.maximumNumberOfLines = 1
            name.alignment = .center
            name.toolTip = name.stringValue
            name.setFrameSize(NSSize(width: 310, height: name.fittingSize.height))
            alert.accessoryView = name
        }
        alert.runModal()
    }

    private static func passphrase(creating: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = creating ? "Protect your backup" : "Unlock your backup"
        alert.informativeText = creating
            ? "Choose at least 12 characters. Keep this passphrase safe. Swell can’t recover it. The encrypted backup includes tracker links, metadata and progress. Downloaded files are excluded."
            : "Enter the passphrase you used to protect this backup. Only restore a file you trust."
        let field = NSSecureTextField()
        let confirm = NSSecureTextField()
        field.placeholderString = "Passphrase"
        field.setAccessibilityLabel("Backup passphrase")
        confirm.placeholderString = "Confirm passphrase"
        confirm.setAccessibilityLabel("Confirm passphrase")
        let fields = NSStackView(views: creating ? [field, confirm] : [field])
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = 8
        fields.frame = NSRect(x: 0, y: 0, width: 310, height: creating ? 56 : 24)
        for control in fields.arrangedSubviews { control.widthAnchor.constraint(equalToConstant: 310).isActive = true }
        alert.accessoryView = fields
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: creating ? "Back Up" : "Continue")
        alert.addButton(withTitle: "Cancel")
        while alert.runModal() == .alertFirstButtonReturn {
            let value = field.stringValue
            if !value.isEmpty, value.utf8.count <= 1024,
               !creating || (value.trimmingCharacters(in: .whitespacesAndNewlines).count >= 12 &&
                             value == confirm.stringValue) { return value }
            alert.informativeText = creating
                ? "Enter the same passphrase in both fields. Use at least 12 characters and up to 1,024 bytes."
                : "Enter a passphrase up to 1,024 bytes."
        }
        return nil
    }

    @MainActor private final class CancelTarget: NSObject {
        let progress = Progress(totalUnitCount: -1)
        let status = NSTextField(labelWithString: "")
        @objc func cancel(_ sender: NSButton) {
            progress.cancel()
            sender.isEnabled = false
            status.stringValue = "Cancelling…"
        }
    }

    private static func run<T: Sendable>(_ title: String,
                                         work: @escaping @Sendable (Progress) throws -> T) async throws -> T {
        let target = CancelTarget()
        let progress = target.progress
        let cancel = NSButton(title: "Cancel", target: target, action: #selector(CancelTarget.cancel(_:)))
        cancel.keyEquivalent = "\u{1B}"
        let indicator = NSProgressIndicator()
        indicator.style = .spinning
        indicator.startAnimation(nil)
        target.status.stringValue = title
        target.status.widthAnchor.constraint(greaterThanOrEqualToConstant: target.status.fittingSize.width).isActive = true
        let content = NSStackView(views: [indicator, target.status, cancel])
        content.spacing = 12
        content.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: content.fittingSize),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = "Swell"
        panel.contentView = content
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        // AppKit selects the only button when Keyboard Navigation is on.
        // Let Tab reach Cancel and retain its Escape shortcut.
        if panel.firstResponder === cancel { panel.makeFirstResponder(nil) }
        defer { withExtendedLifetime(target) { panel.close() } }
        return try await Task.detached(priority: .userInitiated) { try work(progress) }.value
    }

    private static func begin() -> Bool {
        guard !busy else {
            message("Library busy", "Wait for the current backup or restore to finish.")
            return false
        }
        // Acquire before entering any nested AppKit run loop.
        busy = true
        return true
    }

    static func export(store: GUIStore) {
        guard begin() else { return }
        let panel = NSSavePanel()
        panel.title = "Back Up Library"
        panel.allowedContentTypes = [fileType]
        panel.nameFieldStringValue = "Swell Library.swellbackup"
        panel.message = "Choose a new file. Existing backups will be kept."
        guard panel.runModal() == .OK, let file = panel.url, let phrase = passphrase(creating: true) else {
            busy = false
            return
        }
        Task {
            defer { busy = false }
            let token = BackupArchive.token()
            let snapshot = root.appendingPathComponent(".backup-" + token + ".json")
            let support = root
            do {
                let preferences = try JSONEncoder().encode(BackupViewSettings(defaults: .standard))
                store.send(.libraryCommand(ids: "", operation: "backupSnapshot", value: token))
                guard FileManager.default.fileExists(atPath: snapshot.path) else { throw BackupArchive.Failure.pending }
                let count = try await run("Encrypting library…") { progress in
                    let session: Data
                    do {
                        defer { try? FileManager.default.removeItem(at: snapshot) }
                        session = try BackupArchive.read(snapshot)
                    }
                    return try BackupArchive.export(session: session, preferences: preferences, root: support,
                                                    home: NSHomeDirectory(), to: file, phrase: phrase, progress: progress)
                }
                let transfers = count == 1 ? "one transfer" : "\(count.formatted()) transfers"
                message("Library backed up", "Saved \(transfers) and library settings.", filename: file.lastPathComponent)
            } catch is CancellationError { return }
            catch {
                message("Couldn’t back up the library", (error as? BackupArchive.Failure)?.errorDescription ??
                        "Check the destination and available disk space. Your library is unchanged.")
            }
        }
    }

    static func restore(store: GUIStore) {
        guard begin() else { return }
        let panel = NSOpenPanel()
        panel.title = "Restore Library"
        panel.allowedContentTypes = [fileType]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let file = panel.url, let phrase = passphrase(creating: false) else {
            busy = false
            return
        }
        Task {
            defer { busy = false }
            do {
                let previous = try JSONEncoder().encode(BackupViewSettings(defaults: .standard))
                let support = root
                let stage = try await run("Checking backup…") { progress in
                    try BackupArchive.stage(file, phrase: phrase, root: support, previous: previous, progress: progress)
                }
                var queued = false
                defer { if !queued { try? FileManager.default.removeItem(at: stage.folder) } }
                let alert = NSAlert()
                alert.alertStyle = .warning
                let transfers = stage.count == 1 ? "one transfer" : "\(stage.count.formatted()) transfers"
                alert.messageText = "Restore \(transfers) and library settings?"
                alert.informativeText = "Swell will save a local recovery copy and quit. On the next launch, Swell will replace your library. Restored transfers start paused. Downloaded files stay in place."
                let network = NSButton(checkboxWithTitle: "Restore connection and discovery settings",
                                       target: nil, action: nil)
                network.state = .off
                network.toolTip = "Leave unchecked to keep this Mac’s proxy, privacy choices and network settings."
                network.sizeToFit()
                alert.accessoryView = network
                alert.addButton(withTitle: "Quit and Restore").hasDestructiveAction = true
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                let request = stage.token + (network.state == .on ? "1" : "0")
                store.send(.libraryCommand(ids: "", operation: "backupSnapshot", value: "restore-" + request))
                let receipt = root.appendingPathComponent(".restore-request")
                guard (try? BackupArchive.read(receipt, max: 33)) == Data(request.utf8) else {
                    throw BackupArchive.Failure.pending
                }
                queued = true
                NSApp.terminate(nil)
            } catch is CancellationError { return }
            catch {
                message("Couldn’t restore the library", (error as? BackupArchive.Failure)?.errorDescription ??
                        "Check the backup and available disk space. Your library is unchanged.")
            }
        }
    }

    static func finishRestore(controls: TorrentLibraryControls) {
        let support = root
        Task.detached(priority: .utility) { BackupArchive.retireAbandonedWork(in: support) }
        let result = root.appendingPathComponent(".restore-result")
        guard let data = try? BackupArchive.read(result, max: 32) else { return }
        let token = String(decoding: data, as: UTF8.self)
        defer { try? FileManager.default.removeItem(at: result) }
        guard token.utf8.count == 32, token.allSatisfy(\.isHexDigit) else {
            message("Restore cancelled", "Swell kept your previous library. Check the backup and quit cleanly before trying again.")
            return
        }
        let folder = root.appendingPathComponent("Restored-" + token, isDirectory: true)
        let file = folder.appendingPathComponent("preferences.json")
        let alert = NSAlert()
        let applied: Bool
        do {
            let preferences = try BackupArchive.read(file, max: 4 << 20)
            try JSONDecoder().decode(BackupViewSettings.self, from: preferences).apply(to: controls, defaults: .standard)
            applied = true
        } catch { applied = false }
        alert.messageText = applied ? "Library restored" : "Library restored without view preferences"
        alert.informativeText = "All transfers are paused. Check file locations before resuming. Swell will verify your downloads when you resume."
        alert.addButton(withTitle: "Done")
        alert.addButton(withTitle: "Show Previous Library")
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent("Previous session.json")])
        }
        if applied { try? FileManager.default.removeItem(at: file) }
    }
}

struct LibraryBackupStatus: ViewModifier {
    @EnvironmentObject private var controls: TorrentLibraryControls
    let ready: Bool

    func body(content: Content) -> some View {
        content.onChange(of: ready, initial: true) { _, ready in
            if ready { DispatchQueue.main.async { LibraryBackup.finishRestore(controls: controls) } }
        }
    }
}
