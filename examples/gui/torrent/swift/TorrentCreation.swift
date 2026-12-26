import AppKit
import SwiftUI
import Foundation
import CryptoKit
import Darwin

/// Only the file inventory, metainfo, hash stacks and one read buffer
/// are kept in memory. Hybrids compute both sets of hashes in one pass.
enum TorrentCreation {
    enum Format: String, CaseIterable, Sendable {
        case v1 = "v1", hybrid = "Hybrid", v2 = "v2"
        var hasV1: Bool { self != .v2 }
        var hasV2: Bool { self != .v1 }
    }

    struct Problem: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    struct Stamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let length: Int64
        let seconds: Int
        let nanoseconds: Int
        let changeSeconds: Int
        let changeNanoseconds: Int

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
            length = value.st_size
            seconds = value.st_mtimespec.tv_sec
            nanoseconds = value.st_mtimespec.tv_nsec
            changeSeconds = value.st_ctimespec.tv_sec
            changeNanoseconds = value.st_ctimespec.tv_nsec
        }
    }

    struct Entry: Sendable {
        let url: URL
        let path: String
        let stamp: Stamp
    }

    struct Source: Sendable {
        let url: URL
        let directory: Bool
        let files: [Entry]
        let bytes: Int64
        let alignedCounts: [Int64]

        /// Read-only seeding uses the enclosing folder for both source types.
        /// The engine opens the original file or folder directly underneath.
        var parent: URL { url.deletingLastPathComponent() }

        var automaticPieceSize: Int {
            // Aim for roughly two thousand pieces on a typical download.
            pieceSizes.first { bytes <= Int64($0) * 2048 } ?? pieceSizes.last!
        }

        func count(for size: Int, format: Format = .v1) -> Int64 {
            if !format.hasV2 { return 1 + (bytes - 1) / Int64(size) }
            guard let index = pieceSizes.firstIndex(of: size) else { return 0 }
            return alignedCounts[index]
        }
    }

    static let pieceSizes = (14...24).map { 1 << $0 }
    // Same limit as the client's magnet metadata exchange.
    private static let maxMetadata = 64 * 1024 * 1024

    static func trackers(_ text: String, isPrivate: Bool, format: Format = .v1) throws -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let item = TrackerTiers.canonicalScheme(line.trimmingCharacters(in: .whitespaces))
            guard !item.isEmpty else { continue }
            guard !item.contains(where: \.isWhitespace),
                  let components = URLComponents(string: item),
                  let scheme = components.scheme?.lowercased(),
                  ["http", "https", "udp", "ws", "wss"].contains(scheme),
                  let host = components.host, !host.isEmpty,
                  components.fragment == nil, components.url != nil,
                  components.port.map({ 1...65535 ~= $0 }) ?? (scheme != "udp") else {
                throw Problem("Enter one HTTP, HTTPS, UDP, WS or WSS tracker URL per line. UDP trackers need a port.")
            }
            if scheme == "ws" || scheme == "wss" {
                guard !isPrivate else {
                    throw Problem("Private torrents cannot use WebTorrent. Use HTTP, HTTPS or UDP trackers.")
                }
                guard format.hasV1 else {
                    throw Problem("Choose v1 or Hybrid to use WebSocket trackers.")
                }
                guard components.user == nil, components.password == nil else {
                    throw Problem("Remove the username and password from the WebSocket tracker URL.")
                }
            }
            if seen.insert(item).inserted { result.append(item) }
        }
        if isPrivate && result.isEmpty {
            throw Problem("Private torrents need a tracker so peers can find each other.")
        }
        return result
    }

    private static func attributes(_ url: URL) throws -> stat {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            throw Problem("Could not inspect “\(url.lastPathComponent)”. Check the drive and file permissions.")
        }
        return value
    }

    private static func outputStamp(_ target: URL) throws -> Stamp? {
        var value = stat()
        if lstat(target.path, &value) != 0 {
            if errno == ENOENT { return nil }
            throw Problem("Check the output folder and its permissions.")
        }
        guard value.st_mode & S_IFMT == S_IFREG else {
            throw Problem("Choose a regular file as the torrent destination.")
        }
        return Stamp(value)
    }

    private static func publish(_ data: Data, at target: URL, replacing original: Stamp?) throws {
        guard try outputStamp(target) == original else {
            throw Problem("The destination changed while hashing. Check the file and save again.")
        }
        if original != nil {
            try data.write(to: target, options: .atomic)
        } else {
            // A new destination can appear while a large torrent is being
            // written. Publish a complete sibling without replacing it.
            let temporary = target.deletingLastPathComponent()
                .appendingPathComponent(".\(UUID().uuidString).torrent.tmp")
            try data.write(to: temporary, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: temporary, to: target)
        }
    }

    static func inspect(_ input: URL) throws -> Source {
        try Task.checkCancellation()
        let root = input.standardizedFileURL
        let info = try attributes(root)
        let directory = (info.st_mode & S_IFMT) == S_IFDIR
        guard directory || (info.st_mode & S_IFMT) == S_IFREG else {
            throw Problem("Choose a regular file or a folder. Symbolic links are excluded.")
        }
        let name = root.lastPathComponent
        guard !name.isEmpty, name != "/", !name.contains("\\") else {
            throw Problem("Choose a named file or folder without backslashes.")
        }
        var files: [Entry] = []
        var bytes: Int64 = 0
        var counts = [Int64](repeating: 0, count: pieceSizes.count)

        func append(_ url: URL, path: String, value: stat) throws {
            guard !path.isEmpty, !path.contains("\\"), path.utf8.dropFirst().first != UInt8(ascii: ":") else {
                throw Problem("“\(path)” is not a supported torrent path. Rename it and try again.")
            }
            let (total, overflow) = bytes.addingReportingOverflow(value.st_size)
            guard value.st_size >= 0, !overflow else { throw Problem("The total file size is too large.") }
            bytes = total
            // v2 starts every file at a piece boundary. Compute all selectable
            // counts here so progress updates never rescan the file list.
            if value.st_size > 0 {
                var pieces = 1 + (value.st_size - 1) / Int64(pieceSizes[0])
                for index in counts.indices {
                    counts[index] += pieces
                    pieces = (pieces + 1) / 2
                }
            }
            files.append(Entry(url: url, path: path, stamp: Stamp(value)))
        }

        if directory {
            var failure: Error?
            guard let enumerator = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [], options: [.skipsHiddenFiles],
                errorHandler: { _, error in failure = error; return false }
            ) else { throw Problem("The selected folder could not be opened.") }
            for case let url as URL in enumerator {
                try Task.checkCancellation()
                let entry = try attributes(url)
                guard (entry.st_mode & S_IFMT) == S_IFREG else { continue }
                // The enumerator can resolve mounted or aliased parent paths.
                let path = url.pathComponents.suffix(enumerator.level).joined(separator: "/")
                try append(url, path: path, value: entry)
            }
            if let failure { throw failure }
            // Stable byte ordering makes the info hash independent of locale.
            files.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        } else {
            try append(root, path: name, value: info)
        }
        guard bytes > 0 else { throw Problem("Choose a source with at least one nonempty file.") }
        return Source(url: root, directory: directory, files: files, bytes: bytes, alignedCounts: counts)
    }

    /// Construct both descriptions of a hybrid in one pass over the files.
    /// Root slots in the encoded tree are filled as each file finishes.
    static func create(from source: Source, at target: URL, pieceSize: Int,
                       trackers: String, isPrivate: Bool, format: Format = .v1,
                       progress: @Sendable (Double) -> Void) throws {
        try Task.checkCancellation()
        let urls = try self.trackers(trackers, isPrivate: isPrivate, format: format)
        guard pieceSizes.contains(pieceSize) else { throw Problem("Choose a supported piece size.") }
        let count = source.count(for: pieceSize, format: format)
        guard count <= Int64(maxMetadata / (format.hasV2 ? 32 : 20)) else {
            throw Problem("Choose a larger piece size to reduce the torrent's metadata.")
        }
        // Never allow a save panel to replace part of the source payload.
        let original = try outputStamp(target)
        if let original {
            guard !source.files.contains(where: {
                $0.stamp.device == original.device && $0.stamp.inode == original.inode
            }) else { throw Problem("Save the torrent separately from the source files.") }
        }
        // BEP 52 orders dictionary keys by the bytes of each component.
        // For example, dir/item precedes dir-a, unlike flat path sorting.
        let files = format.hasV2 ? source.files.sorted(by: treeOrder) : source.files
        let mustAlign = format == .hybrid && files.count > 1
        func padding(_ file: Entry) -> Int {
            let tail = Int(file.stamp.length % Int64(pieceSize))
            return mustAlign && tail > 0 ? pieceSize - tail : 0
        }

        var encoded = Bencode()
        encoded.append("d")
        if let first = urls.first {
            encoded.string("announce")
            encoded.string(first)
            if urls.count > 1 {
                encoded.string("announce-list")
                encoded.append("l")
                for url in urls {
                    encoded.append("l")
                    encoded.string(url)
                    encoded.append("e")
                }
                encoded.append("e")
            }
        }
        encoded.string("created by")
        encoded.string("Swell")
        encoded.string("info")
        let infoStart = encoded.data.count
        encoded.append("d")
        let roots = format.hasV2 ? try encoded.tree(files) : []
        if format.hasV1 {
            if source.directory {
                encoded.string("files")
                encoded.append("l")
                for file in files {
                    try Task.checkCancellation()
                    encoded.file(path: file.path, length: file.stamp.length)
                    let gap = padding(file)
                    if gap > 0 { encoded.file(path: ".pad/\(gap)", length: Int64(gap), pad: true) }
                    guard encoded.data.count - infoStart <= maxMetadata else { throw tooLarge }
                }
                encoded.append("e")
            } else {
                encoded.string("length")
                encoded.integer(source.bytes)
            }
        }
        if format.hasV2 {
            encoded.string("meta version")
            encoded.integer(2)
        }
        encoded.string("name")
        encoded.string(source.url.lastPathComponent)
        encoded.string("piece length")
        encoded.integer(Int64(pieceSize))
        let hashBytes = format.hasV1 ? 20 * Int(count) : 0
        if format.hasV1 {
            encoded.string("pieces")
            encoded.append("\(hashBytes):")
        }
        let hashStart = encoded.data.count
        let suffix = isPrivate ? "7:privatei1ee" : "e"
        let infoBytes = hashStart - infoStart + hashBytes + suffix.utf8.count
        // The metadata cache wraps v2 info and its layer dictionary in a
        // small bencoded envelope with a six-byte format marker.
        let envelope = format.hasV2 ? 6 + "d4:info12:piece layersdee".utf8.count : 0
        let layerBudget = maxMetadata - infoBytes - envelope
        guard layerBudget >= 0 else { throw tooLarge }
        func layerSize(_ bytes: Int) -> Int {
            // A 32-byte root key and the layer's bencoded byte-string prefix.
            bytes + 36 + String(bytes).utf8.count
        }
        if format.hasV2 {
            // Reject individually impossible layers before reading the payload.
            // Account for shared layers only once after the roots are known.
            for file in files where file.stamp.length > pieceSize {
                let hashes = 1 + (file.stamp.length - 1) / Int64(pieceSize)
                guard layerSize(32 * Int(hashes)) <= layerBudget else { throw tooLarge }
            }
        }
        var layerBytes = 0
        var layers: [Data: Data] = [:]
        var legacy = LegacyHashes(size: pieceSize)
        var processed: Int64 = 0
        var lastUpdate = ContinuousClock.now
        progress(0)
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            var modern = format.hasV2 ? FileTree(length: file.stamp.length, pieceSize: pieceSize) : nil
            try read(file) { data in
                if format.hasV1 { legacy.update(data, into: &encoded.data) }
                modern?.update(data)
                processed += Int64(data.count)
                if lastUpdate.duration(to: .now) >= .milliseconds(100) {
                    progress(Double(processed) / Double(source.bytes))
                    lastUpdate = .now
                }
            }
            if mustAlign { try legacy.pad(padding(file), into: &encoded.data) }
            if let result = modern?.finish() {
                let offset = roots[index]
                encoded.data.replaceSubrange(offset ..< offset + 32, with: result.root)
                if !result.layer.isEmpty {
                    if let existing = layers[result.root] {
                        guard existing == result.layer else { throw Problem("Conflicting piece layers.") }
                    } else {
                        layerBytes += layerSize(result.layer.count)
                        guard layerBytes <= layerBudget else { throw tooLarge }
                        layers[result.root] = result.layer
                    }
                }
            }
        }
        if format.hasV1 { legacy.finish(into: &encoded.data) }
        guard encoded.data.count - hashStart == hashBytes else {
            throw Problem("The number of hashes does not match the file layout.")
        }
        encoded.append(suffix)
        if format.hasV2 {
            encoded.string("piece layers")
            encoded.append("d")
            for key in layers.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                try Task.checkCancellation()
                encoded.bytes(key)
                encoded.bytes(layers.removeValue(forKey: key)!)
            }
            encoded.append("e")
        }
        encoded.append("e")
        // A file read early in the stream may have been replaced while
        // hashing the rest of a folder. Check the inventory before publishing.
        for file in files {
            try Task.checkCancellation()
            guard try Stamp(attributes(file.url)) == file.stamp else {
                throw Problem("“\(file.path)” changed after selection. Choose the source again.")
            }
        }
        try Task.checkCancellation()
        try publish(encoded.data, at: target, replacing: original)
        progress(1)
    }

    private static let tooLarge = Problem("This torrent has too much metadata. Choose fewer files or a larger piece size.")

    private static func treeOrder(_ left: Entry, _ right: Entry) -> Bool {
        let slash = UInt8(ascii: "/")
        return left.path.utf8.lexicographicallyPrecedes(right.path.utf8) { a, b in
            (a == slash ? 0 : a) < (b == slash ? 0 : b)
        }
    }

    /// The v1 stream can span files. In a hybrid the synthetic .pad entries
    /// are part of this stream, but never enter the v2 hashes or the disk.
    private struct LegacyHashes {
        let size: Int
        private var digest = Insecure.SHA1()
        private var inPiece = 0
        private static let zeros = Data(repeating: 0, count: 64 * 1024)

        init(size: Int) { self.size = size }

        mutating func update(_ data: Data, into output: inout Data) {
            var start = data.startIndex
            while start < data.endIndex {
                let count = min(size - inPiece, data.endIndex - start)
                digest.update(data: data[start ..< start + count])
                inPiece += count
                start += count
                if inPiece == size { finish(into: &output) }
            }
        }

        mutating func pad(_ count: Int, into output: inout Data) throws {
            var remaining = count
            while remaining > 0 {
                try Task.checkCancellation()
                let n = min(remaining, Self.zeros.count)
                update(Self.zeros.prefix(n), into: &output)
                remaining -= n
            }
        }

        mutating func finish(into output: inout Data) {
            guard inPiece > 0 else { return }
            output.append(contentsOf: digest.finalize())
            digest = Insecure.SHA1()
            inPiece = 0
        }
    }

    /// One pending node per height, regardless of the file or piece size.
    /// An absent BEP 52 leaf is a zero digest. At higher levels the filler
    /// is the root of a complete subtree of those missing leaves.
    private struct Merkle {
        typealias Hash = SHA256.Digest
        private var pending: [Hash?] = []
        private(set) var count = 0
        private static let filler: [Data] = {
            var nodes = [Data(repeating: 0, count: 32)]
            for _ in 1...32 {
                let child = nodes.last!
                nodes.append(Data(SHA256.hash(data: child + child)))
            }
            return nodes
        }()

        private static func parent(_ left: Hash, _ right: Hash?, height: Int) -> Hash {
            var hash = SHA256()
            left.withUnsafeBytes { hash.update(bufferPointer: $0) }
            if let right { right.withUnsafeBytes { hash.update(bufferPointer: $0) } }
            else { hash.update(data: filler[height]) }
            return hash.finalize()
        }

        mutating func append(_ value: Hash) {
            var hash = value
            var height = 0
            while height < pending.count, let left = pending[height] {
                hash = Self.parent(left, hash, height: height)
                pending[height] = nil
                height += 1
            }
            if height == pending.count { pending.append(hash) }
            else { pending[height] = hash }
            count += 1
        }

        func root(minimumHeight: Int = 0, base: Int = 0) -> Hash {
            let height = max(minimumHeight, Int.bitWidth - (count - 1).leadingZeroBitCount)
            var right: Hash?
            for level in 0..<height {
                if level < pending.count, let left = pending[level] {
                    right = Self.parent(left, right, height: base + level)
                } else if let node = right {
                    right = Self.parent(node, nil, height: base + level)
                }
            }
            // An exact power of two already folded to a single complete node.
            return right ?? pending[height]!
        }

        mutating func reset() {
            count = 0
            pending.removeAll(keepingCapacity: true)
        }
    }

    /// Construct a file root from 16 KiB block hashes. Only files larger
    /// than one piece publish their intermediate roots in "piece layers".
    private struct FileTree {
        private static let blockSize = 16 * 1024
        private let width: Int
        private let layered: Bool
        private var block = SHA256()
        private var inBlock = 0
        private var leaves = Merkle()
        private var pieces = Merkle()
        private var layer = Data()

        init(length: Int64, pieceSize: Int) {
            width = pieceSize / Self.blockSize
            layered = length > pieceSize
        }

        mutating func update(_ data: Data) {
            var start = data.startIndex
            while start < data.endIndex {
                let count = min(Self.blockSize - inBlock, data.endIndex - start)
                block.update(data: data[start ..< start + count])
                inBlock += count
                start += count
                if inBlock == Self.blockSize { finishBlock() }
            }
        }

        private mutating func finishBlock() {
            leaves.append(block.finalize())
            block = SHA256()
            inBlock = 0
            if leaves.count == width { finishPiece() }
        }

        private mutating func finishPiece() {
            let hash = leaves.root(minimumHeight: layered ? width.trailingZeroBitCount : 0)
            pieces.append(hash)
            if layered { layer.append(contentsOf: hash) }
            leaves.reset()
        }

        mutating func finish() -> (root: Data, layer: Data)? {
            if inBlock > 0 { finishBlock() }
            if leaves.count > 0 { finishPiece() }
            guard pieces.count > 0 else { return nil }
            return (Data(pieces.root(base: width.trailingZeroBitCount)), layer)
        }
    }

    private static func read(_ file: Entry, consume: (Data) -> Void) throws {
        let fd = Darwin.open(file.url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Problem("Could not open “\(file.path)” for reading.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var value = stat()
        let changed = Problem("“\(file.path)” changed after selection. Choose the source again.")
        guard fstat(fd, &value) == 0, (value.st_mode & S_IFMT) == S_IFREG, Stamp(value) == file.stamp
        else { throw changed }
        var remaining = file.stamp.length
        while remaining > 0 {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let data = try handle.read(upToCount: Int(min(remaining, 1 << 20))), !data.isEmpty
                else { throw changed }
                consume(data)
                remaining -= Int64(data.count)
            }
        }
        guard fstat(fd, &value) == 0, Stamp(value) == file.stamp else { throw changed }
    }

    /// Call sites encode dictionary keys in byte order as required by BEP 3.
    private struct Bencode {
        var data = Data()
        mutating func append(_ value: String) { data.append(contentsOf: value.utf8) }
        mutating func string(_ value: String) {
            append("\(value.utf8.count):")
            append(value)
        }
        mutating func integer(_ value: Int64) { append("i\(value)e") }
        mutating func bytes(_ value: Data) {
            append("\(value.count):")
            data.append(value)
        }

        mutating func file(path: String, length: Int64, pad: Bool = false) {
            append("d")
            if pad {
                string("attr")
                string("p")
            }
            string("length")
            integer(length)
            string("path")
            append("l")
            for component in path.split(separator: "/") { string(String(component)) }
            append("ee")
        }

        // Files are already ordered by component. Keep just the open
        // directory names, and close each dictionary at its last child.
        mutating func tree(_ files: [Entry]) throws -> [Int] {
            string("file tree")
            append("d")
            var offsets: [Int] = []
            var open: [Substring] = []
            let placeholder = Data(repeating: 0, count: 32)
            for file in files {
                try Task.checkCancellation()
                let parts = file.path.split(separator: "/")
                guard let name = parts.last, parts.count <= 507 else {
                    throw Problem("Choose a folder with fewer nested directories.")
                }
                var common = 0
                while common < open.count, common < parts.count - 1,
                      open[common].utf8.elementsEqual(parts[common].utf8) { common += 1 }
                while open.count > common {
                    append("e")
                    open.removeLast()
                }
                for folder in parts.dropLast().dropFirst(common) {
                    string(String(folder))
                    append("d")
                    open.append(folder)
                }
                string(String(name))
                append("d0:d")
                string("length")
                integer(file.stamp.length)
                if file.stamp.length > 0 {
                    string("pieces root")
                    append("32:")
                    offsets.append(data.count)
                    data.append(placeholder)
                } else {
                    offsets.append(0)
                }
                append("ee")
                guard data.count <= maxMetadata else { throw tooLarge }
            }
            append(String(repeating: "e", count: open.count + 1))
            return offsets
        }
    }
}

@MainActor
final class TorrentCreator: ObservableObject {
    @Published private(set) var source: TorrentCreation.Source?
    @Published var trackers = ""
    @Published var isPrivate = false
    @Published var format = TorrentCreation.Format.v1
    @Published var pieceSize = 0
    @Published private(set) var busy = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var saved: URL?
    @Published private(set) var error = ""

    private var work: Task<Void, Never>?
    private var operation = UUID()

    var trackerError: String? {
        do {
            _ = try TorrentCreation.trackers(trackers, isPrivate: isPrivate, format: format)
            return nil
        } catch { return error.localizedDescription }
    }

    private func start() -> UUID {
        cancel()
        busy = true
        progress = 0
        saved = nil
        error = ""
        return operation
    }

    func inspect(_ url: URL) {
        let id = start()
        source = nil
        work = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let inventory = try TorrentCreation.inspect(url)
                await self?.finish(id, inventory: inventory)
            } catch {
                await self?.finish(id, error: error.localizedDescription)
            }
        }
    }

    func create(_ source: TorrentCreation.Source, at url: URL) {
        let id = start()
        let size = pieceSize == 0 ? source.automaticPieceSize : pieceSize
        let format = self.format
        let trackers = self.trackers
        let isPrivate = self.isPrivate
        work = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try TorrentCreation.create(from: source, at: url, pieceSize: size,
                                           trackers: trackers, isPrivate: isPrivate, format: format) { [weak self] value in
                    Task { @MainActor in
                        guard let self, self.busy, self.operation == id else { return }
                        self.progress = max(value, self.progress)
                    }
                }
                await self?.finish(id, saved: url)
            } catch {
                await self?.finish(id, error: error.localizedDescription)
            }
        }
    }

    private func finish(_ id: UUID, inventory: TorrentCreation.Source? = nil,
                        saved: URL? = nil, error: String = "") {
        guard id == operation else { return }
        if let inventory { source = inventory }
        self.saved = saved
        self.error = error
        work = nil
        busy = false
    }

    func cancel() {
        operation = UUID()
        work?.cancel()
        work = nil
        busy = false
    }
}

struct TorrentCreationForm: View {
    @ObservedObject var creator: TorrentCreator
    let close: () -> Void
    let review: (URL) -> Void
    @EnvironmentObject private var panels: TorrentPanels

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let saved = creator.saved {
                savedConfirmation(saved)
            } else {
                let trackerError = creator.trackerError
                VStack(alignment: .leading, spacing: 18) {
                    source
                    formatOptions
                    trackers
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 18)
                .disabled(creator.busy)
                creationStatus(trackerError: trackerError)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                TorrentSheetActions {
                    Spacer()
                    if creator.busy {
                        Button("Stop", action: creator.cancel)
                            .keyboardShortcut(.cancelAction)
                    } else {
                        Button("Cancel", role: .cancel, action: close)
                            .keyboardShortcut(.cancelAction)
                        Button("Create and Save…", action: save)
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                            .disabled(creator.source == nil || trackerError != nil)
                    }
                }
            }
        }
    }

    @ViewBuilder private func savedConfirmation(_ saved: URL) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                TorrentSourceSummary(name: saved.lastPathComponent, path: saved.path,
                                     symbol: "checkmark.circle.fill")
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                    .fixedSize()
            }
            Text("Review the torrent to seed the original files or choose a download folder.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        TorrentSheetActions {
            Button("Create Another…", action: choose)
            Spacer()
            Button("Done", action: close).keyboardShortcut(.cancelAction)
            Button("Review Torrent") { review(saved) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
    }

    private var source: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if let source = creator.source {
                    TorrentSourceSummary(name: source.url.lastPathComponent, path: source.url.path,
                                         symbol: source.directory ? "folder" : "doc")
                } else {
                    Text("Source").font(.headline)
                    Spacer()
                }
                Button(creator.source == nil ? "Choose File or Folder…" : "Change Source…", action: choose)
                    .fixedSize()
                    .keyboardShortcut("o", modifiers: .command)
            }
            if let source = creator.source {
                let size = creator.pieceSize == 0 ? source.automaticPieceSize : creator.pieceSize
                let count = source.count(for: size, format: creator.format)
                let files = source.files.count == 1 ? "1 file" : "\(source.files.count) files"
                let pieces = count == 1 ? "1 piece" : "\(count.formatted()) pieces"
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(files) · \(formatBytes(Double(source.bytes))) · \(pieces) · \(formatBytes(Double(size))) per piece")
                        .monospacedDigit()
                    if source.directory {
                        Text("Hidden files and symbolic links are excluded.")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var formatOptions: some View {
        HStack(spacing: 18) {
            Picker("Format", selection: $creator.format) {
                ForEach(TorrentCreation.Format.allCases, id: \.self) { format in
                    Text(format.rawValue).tag(format)
                }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .help("v1 supports older clients. Hybrid supports both versions. v2 requires a BEP 52 client.")
            Spacer(minLength: 0)
            Picker("Piece size", selection: $creator.pieceSize) {
                Text("Automatic").tag(0)
                ForEach(TorrentCreation.pieceSizes, id: \.self) { size in
                    Text(formatBytes(Double(size))).tag(size)
                }
            }
            .fixedSize()
        }
    }

    private var trackers: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Trackers").font(.headline)
                Spacer()
                Toggle("Private torrent", isOn: $creator.isPrivate)
                    .toggleStyle(.checkbox)
                    .help("Private torrents require a tracker and disable peer discovery outside trackers.")
            }
            TextEditor(text: $creator.trackers)
                .font(.system(.body, design: .monospaced))
                .autocorrectionDisabled()
                .frame(height: 76)
                .padding(4)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: .separatorColor)))
                .accessibilityLabel("Tracker URLs, one per line")
            Text(creator.isPrivate
                 ? "Enter one HTTP, HTTPS or UDP tracker per line. Private torrents require a tracker."
                 : "Enter one tracker per line, or leave this blank to use peer discovery. WebTorrent uses WS or WSS trackers with v1 and hybrid torrents.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func creationStatus(trackerError: String?) -> some View {
        if creator.busy {
            if creator.source != nil {
                ProgressView(value: creator.progress) {
                    Text("Hashing pieces…")
                } currentValueLabel: {
                    Text(creator.progress, format: .percent).monospacedDigit()
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Reading file list…")
                }
            }
        } else if let problem = trackerError ?? (creator.error.isEmpty ? nil : creator.error) {
            TorrentSheetIssue(message: problem)
        } else {
            Text("Saving creates a .torrent file. Sharing starts only after you add it.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.title = "Choose Source"
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panels.present(panel) { url in creator.inspect(url) }
    }

    private func save() {
        guard let source = creator.source, !creator.busy, creator.trackerError == nil else { return }
        let panel = NSSavePanel()
        panel.title = "Save Torrent"
        panel.allowedContentTypes = [TorrentPanels.torrentType]
        panel.canCreateDirectories = true
        panel.directoryURL = source.parent
        panel.nameFieldStringValue = source.url.lastPathComponent + ".torrent"
        panels.present(panel) { url in creator.create(source, at: url) }
    }
}
