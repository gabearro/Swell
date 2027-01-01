import AppKit
import Observation
import SwiftUI

enum PiecePalette {
    static let verified = Color(red: 0.10, green: 0.69, blue: 0.43)
    static let optimistic = Color(red: 0.12, green: 0.74, blue: 0.83)
    static let pending = Color(red: 1.0, green: 0.62, blue: 0.04)
    static let partial = Color(red: 0.369, green: 0.361, blue: 0.902)
    static let failed = Color(red: 1.0, green: 0.263, blue: 0.227)
}

/// Indices are zero-based and refer to the full torrent, even for a
/// compressed sidebar strip. A second admission can follow a cancellation.
func recentCheckIndices(_ encoded: String, pieceCount: Int) -> [Int] {
    guard !encoded.isEmpty, pieceCount > 0 else { return [] }
    var indices = Set<Int>()
    for field in encoded.split(separator: ",", maxSplits: 128).prefix(128) {
        if let index = Int(field), index >= 0, index < pieceCount {
            indices.insert(index)
        }
    }
    return indices.sorted()
}

/// The bridge bounds this list to active and recent pieces. Keep it sparse even
/// when the selected torrent contains millions of pieces.
struct PieceActivity {
    struct Record {
        let requests: Int
        let received, total: Int?
        fileprivate let requesterText: Substring
        let verificationMs: Double?
        fileprivate let contributorText: Substring

        // Peer lists are only shown in the inspector. Decoding the labels of
        // every other piece on each heartbeat would dominate the parse.
        private func labels(_ field: Substring) -> [String] {
            field.split(separator: "|").map { $0.removingPercentEncoding ?? String($0) }
        }

        var requesters: [String] { labels(requesterText) }
        var contributors: [String] { labels(contributorText) }

        var blocks: String? {
            guard let received, let total else { return nil }
            return "\(received) of \(total) blocks"
        }
    }

    private(set) var records: [Int: Record] = [:]
    let active: [Int]

    init(_ text: String, pieceCount: Int) {
        for item in text.split(separator: ",") {
            let f = item.split(separator: ":", maxSplits: 6, omittingEmptySubsequences: false)
            guard f.count >= 4, let index = Int(f[0]), index >= 0, index < pieceCount,
                  let count = Int(f[1]), count >= 0 else { continue }
            let done = Int(f[2]), total = Int(f[3])
            let valid = (done ?? -1) >= 0 && (total ?? 0) > 0 && (done ?? 0) <= (total ?? 0)
            let ms = f.count > 5 ? Double(f[5]) : nil
            records[index] = Record(
                requests: count, received: valid ? done : nil, total: valid ? total : nil,
                requesterText: count > 0 && f.count > 4 ? f[4] : "",
                verificationMs: ms.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
                contributorText: f.count > 6 ? f[6] : "")
        }
        active = records.compactMap { $1.requests > 0 ? $0 : nil }.sorted()
    }

    func next(after selected: Int?) -> Int? {
        active.first { $0 > (selected ?? -1) } ?? active.first
    }
}

enum PieceLayer: String, CaseIterable {
    case state = "State", availability = "Availability", requests = "Requests"

    static func requestBand(_ count: Int) -> UInt8 {
        switch count {
        case 1: return 0x31
        case 2...3: return 0x32
        case 4...7: return 0x33
        case 8...: return 0x34
        default: return 0x30
        }
    }

    func palette(dark: Bool) -> [Color] {
        if self == .availability {
            // Highest contrast for the rarest available pieces in either
            // appearance. Gray is reserved for pieces with no reported copies.
            if dark {
                return [.white.opacity(0.13),
                        Color(red: 0.69, green: 0.96, blue: 1.00),
                        Color(red: 0.33, green: 0.77, blue: 0.97),
                        Color(red: 0.17, green: 0.54, blue: 0.87),
                        Color(red: 0.15, green: 0.34, blue: 0.63)]
            }
            return [.black.opacity(0.11),
                    Color(red: 0.03, green: 0.24, blue: 0.65),
                    Color(red: 0.08, green: 0.45, blue: 0.83),
                    Color(red: 0.26, green: 0.65, blue: 0.91),
                    Color(red: 0.61, green: 0.85, blue: 0.98)]
        }
        let empty = dark ? Color.white.opacity(0.06) : Color.black.opacity(0.06)
        return [empty, .cyan, .blue, .indigo, .purple]
    }
}

/// One scale for the entire connected swarm. The legend, visible tiles and
/// inspector all use the same snapshot, including during a live refresh.
struct SwarmAvailability: Sendable {
    struct Source: Equatable, Sendable {
        let owner, count: Int
        let encoded: String
        fileprivate let width: Int
        fileprivate static let digits: [Int] = {
            var result = [Int](repeating: -1, count: 256)
            let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
            for (value, byte) in alphabet.utf8.enumerated() { result[Int(byte)] = value }
            return result
        }()

        init?(_ encoded: String, count: Int, owner: Int) {
            guard count > 0 else { return nil }
            let length = encoded.utf8.count
            if encoded.utf8.first == 58 { // ":" followed by fixed-width base64 digits.
                guard (length - 1) % count == 0 else { return nil }
                width = (length - 1) / count
                guard (2...6).contains(width) else { return nil }
            } else {
                guard length == count else { return nil }
                width = 1
            }
            self.encoded = encoded
            self.owner = owner
            self.count = count
        }

        fileprivate func withBytes<T>(_ read: (UnsafeBufferPointer<UInt8>) -> T) -> T {
            encoded.utf8.withContiguousStorageIfAvailable(read) ??
                Array(encoded.utf8).withUnsafeBufferPointer(read)
        }

        fileprivate func copies(_ piece: Int, in bytes: UnsafeBufferPointer<UInt8>) -> Int? {
            guard piece >= 0, piece < count else { return nil }
            let start = (width == 1 ? 0 : 1) + piece * width
            var value = 0
            for i in start..<(start + width) {
                let digit = Self.digits[Int(bytes[i])]
                guard digit >= 0 else { return nil }
                value = (value << 6) | digit
            }
            return value <= Int32.max ? value : nil
        }

        func copies(_ piece: Int) -> Int? { withBytes { copies(piece, in: $0) } }

        // A bounded scan can supply the first frame directly. Wider counts
        // may need a sparse histogram and sorting, so keep that limit lower.
        var needsWorker: Bool { count > (width <= 2 ? 32_768 : 512) }

        func matchesLayout(of other: Source) -> Bool {
            owner == other.owner && count == other.count
        }

        // Older one-digit snapshots saturated at 63. Wide counts are exact.
        func saturated(_ count: Int) -> Bool { width == 1 && count == 63 }

        func peers(_ copies: Int, spoken: Bool = false) -> String {
            if saturated(copies) { return spoken ? "63 or more peers" : "63+ peers" }
            return copies == 1 ? "1 peer" : "\(copies.formatted()) peers"
        }
    }

    struct Band: Equatable, Sendable {
        let lower, upper, pieces, tone: Int
        let saturated: Bool

        var label: String {
            if saturated { return "\(lower)+" }
            return lower == upper ? "\(lower)" : "\(lower)–\(upper)"
        }

        var description: String {
            let peers: String
            if saturated { peers = "\(lower) or more peers" }
            else if lower != upper { peers = "\(lower) to \(upper) peers" }
            else { peers = lower == 1 ? "1 peer" : "\(lower) peers" }
            return "\(peers) · \(pieces.formatted()) \(pieces == 1 ? "piece" : "pieces")"
        }
    }

    let source: Source
    let bands: [Band]

    init?(_ source: Source) {
        // Dense counts cover the typical case. A large peer count must not
        // allocate a table proportional to its value.
        var small = [Int](repeating: 0, count: source.width == 1 ? 64 : 4096)
        var high = [Int: Int]()
        let valid = source.withBytes { bytes in
            if source.width == 1 {
                let digits = Source.digits
                for i in bytes.indices {
                    if i & 0x3fff == 0 && source.needsWorker && Task.isCancelled { return false }
                    let copies = digits[Int(bytes[i])]
                    guard copies >= 0 else { return false }
                    small[copies] += 1
                }
                return true
            }
            for i in 0..<source.count {
                if i & 0x3fff == 0 && source.needsWorker && Task.isCancelled { return false }
                guard let copies = source.copies(i, in: bytes) else { return false }
                if copies < small.count { small[copies] += 1 }
                else { high[copies, default: 0] += 1 }
            }
            return true
        }
        guard valid else { return nil }
        var values = (1..<small.count).filter { small[$0] > 0 }
        values.append(contentsOf: high.keys.sorted())
        func frequency(_ count: Int) -> Int { count < small.count ? small[count] : high[count, default: 0] }

        // Give the minimum positive count its own shade. Divide the rest
        // into roughly equal numbers of pieces without splitting ties.
        // A single heavily replicated piece cannot wash out the whole map.
        var result = [Band(lower: 0, upper: 0, pieces: small[0], tone: 0, saturated: false)]
        let groups = min(4, values.count)
        var first = 0, remaining = source.count - small[0]
        for group in 0..<groups {
            let slots = groups - group
            var last = first, pieces = frequency(values[first])
            if group > 0 {
                while last < values.count - slots {
                    let next = pieces + frequency(values[last + 1])
                    if abs(next * slots - remaining) >= abs(pieces * slots - remaining) { break }
                    last += 1
                    pieces = next
                }
            }
            // A uniform swarm gets one midtone, with no implied ranking.
            let tone = groups == 1 ? 2 : 1 + group * 3 / (groups - 1)
            result.append(Band(lower: values[first], upper: values[last], pieces: pieces, tone: tone,
                               saturated: source.saturated(values[last])))
            remaining -= pieces
            first = last + 1
        }
        self.source = source
        bands = result
    }

    // A fast-changing swarm can deliver updates faster than a cold histogram
    // finishes. Complete the active scan and keep only the latest follow-up.
    // Only a different layout, missing data or dismissal cancels a scan.
    @MainActor @Observable final class Cache {
        struct Frame: Sendable {
            let source: Source
            let scale: SwarmAvailability?

            init(_ input: Source) {
                source = input
                scale = SwarmAvailability(input)
            }
        }

        @ObservationIgnored private var small: Frame?
        @ObservationIgnored private var pending: Source?
        @ObservationIgnored private var worker: Task<Frame, Never>?
        private var completed: Frame?

        func frame(for source: Source?) -> Frame? {
            guard let source else { return nil }
            if !source.needsWorker {
                // This memo is presentation-only. Reading it never invalidates
                // the view or requires a second SwiftUI layout pass.
                if small?.source != source { small = Frame(source) }
                return small
            }
            guard let completed, completed.source.matchesLayout(of: source) else { return nil }
            return completed
        }

        func update(_ source: Source?, visible: Bool) {
            guard let source, source.needsWorker else {
                cancel()
                return
            }
            if let previous = pending ?? completed?.source, !previous.matchesLayout(of: source) {
                cancel()
            }
            // Warm one large snapshot when Pieces opens. While another layer
            // is selected, skip all subsequent availability-only work.
            guard visible || (worker == nil && completed == nil) else { return }
            if worker != nil {
                pending = source
            } else if completed?.source != source {
                start(source)
            }
        }

        func cancel() {
            worker?.cancel()
            worker = nil
            pending = nil
            if completed != nil { completed = nil }
        }

        private func start(_ source: Source) {
            pending = source
            let scan = Task.detached(priority: .userInitiated) { Frame(source) }
            worker = scan
            Task { [weak self] in
                let frame = await scan.value
                guard let self, self.worker == scan, let latest = self.pending else { return }
                self.worker = nil
                self.pending = nil
                // A burst can also return to the last displayed snapshot.
                guard self.completed?.source != latest else { return }
                self.completed = frame
                if frame.source != latest { self.start(latest) }
            }
        }
    }

    func rarity(_ copies: Int) -> String? {
        guard copies > 0, bands.count > 2 else { return nil }
        if copies == bands[1].lower { return "Rarest available" }
        if copies == bands.last?.upper { return "Most available" }
        return nil
    }

    var summary: String {
        if bands.count == 1 { return "No connected peer reports having any pieces." }
        let label = bands.count == 2 ? "All available pieces" : "Rarest available"
        return "\(label) · \(bands[1].description)"
    }

    var explanation: String {
        let base = "Counts include only connected peers. Gray means no peer reports a copy."
        if bands.count <= 2 { return base + " " + summary }
        return base + " The highest-contrast blue marks the rarest available pieces. Other shades group higher counts by how many pieces share them."
    }

    func tooltip(_ piece: Int?) -> String {
        guard let piece, let copies = source.copies(piece) else { return explanation }
        var text = "Piece \((piece + 1).formatted()) · \(source.peers(copies))"
        if let rarity = rarity(copies) { text += " · \(rarity)" }
        return text
    }

    func description(of band: Band) -> String {
        if band.tone == 0 { return "No reported copies · \(band.description)" }
        if band.lower == band.upper, let rarity = rarity(band.lower) {
            return "\(rarity) · \(band.description)"
        }
        return band.description
    }

    func cells(in range: Range<Int>) -> [UInt8] {
        source.withBytes { bytes in
            var cells = [UInt8](repeating: 0x30, count: range.count)
            for piece in range {
                guard let copies = source.copies(piece, in: bytes), copies > 0 else { continue }
                var band = 1
                while bands[band].upper < copies { band += 1 }
                cells[piece - range.lowerBound] += UInt8(bands[band].tone)
            }
            return cells
        }
    }
}

/// The footer appears before a piece is inspected. Defer indexing a potentially
/// large file list until the first hover or pin, then use binary searches.
final class PieceFileIndex: Sendable, Decodable {
    struct Entry {
        let start, end: Int
        let path: String
    }
    // The immutable file layout may arrive after the exact map. Refresh only
    // the cache, preserving an open popover for the same transfer.
    final class Cache: ObservableObject {
        private var snapshot: (owner: Int, count: Int, index: PieceFileIndex)?

        func discardUnlessOwned(by owner: Int) {
            if snapshot?.owner != owner { snapshot = nil }
        }

        func index(for files: [TorrentFile], on owner: Int) -> PieceFileIndex {
            if let snapshot, snapshot.owner == owner, snapshot.count == files.count { return snapshot.index }
            let index = PieceFileIndex(files)
            snapshot = (owner, files.count, index)
            return index
        }
    }

    let entries: [Entry]
    let payload: Int
    let hasPadding: Bool

    private struct Builder {
        var offset = 0, payload = 0, items = [Entry]()

        mutating func add(size: Int, pad: Int, path: String) -> Bool {
            guard size >= 0, size <= Int.max - offset, pad >= 0, pad <= Int.max - offset - size else {
                return false
            }
            if size > 0 { items.append(Entry(start: offset, end: offset + size, path: path)) }
            payload += size
            offset += size + pad
            return true
        }
    }

    private init(_ builder: Builder) {
        entries = builder.items
        payload = builder.payload
        hasPadding = builder.offset > builder.payload
    }

    convenience init(_ files: [TorrentFile]) {
        var builder = Builder()
        builder.items.reserveCapacity(files.count)
        for file in files {
            guard let size = Int(exactly: file.size), let pad = Int(exactly: file.padLength),
                  builder.add(size: size, pad: pad, path: file.path) else {
                self.init(Builder())
                return
            }
        }
        self.init(builder)
    }

    // Large layouts arrive only on inspection. Build the binary search index
    // directly from [size, padding, path] rows off the main actor.
    convenience init(from decoder: Decoder) throws {
        var rows = try decoder.unkeyedContainer()
        var builder = Builder()
        builder.items.reserveCapacity(rows.count ?? 0)
        while !rows.isAtEnd {
            if rows.currentIndex % 256 == 0 { try Task.checkCancellation() }
            var row = try rows.nestedUnkeyedContainer()
            let size = try row.decode(Int.self), pad = try row.decode(Int.self)
            let path = try row.decode(String.self)
            guard row.isAtEnd, builder.add(size: size, pad: pad, path: path) else {
                throw DecodingError.dataCorruptedError(in: row, debugDescription: "Invalid file layout")
            }
        }
        self.init(builder)
    }

    static func decode(_ json: String) async -> PieceFileIndex? {
        guard !Task.isCancelled else { return nil }
        return try? JSONDecoder().decode(PieceFileIndex.self, from: Data(json.utf8))
    }

    func matches(_ range: Range<Int>) -> ArraySlice<Entry> {
        func boundary(_ before: (Entry) -> Bool) -> Int {
            var low = 0, high = entries.count
            while low < high {
                let mid = low + (high - low) / 2
                if before(entries[mid]) { low = mid + 1 } else { high = mid }
            }
            return low
        }
        guard !range.isEmpty else { return [] }
        let first = boundary { $0.end <= range.lowerBound }
        let last = boundary { $0.start < range.upperBound }
        return entries[first..<last]
    }
}

private typealias MapState = SwiftUI.State

/// Comprehensive piece map visualization with analytics header and state grid.
///
/// Parses the compact `data` string (one ASCII char per piece) to compute per-state
/// breakdowns, render a proportional distribution bar, and draw the piece grid.
///
/// '0' empty, '1' partial, '2' complete, '3' verified normally, '4' failed,
/// '5' pending optimistic verification, '6' verified optimistically.
struct PieceMapView: View, Equatable {
    let data: String
    let pieceCount: Int
    let isDark: Bool
    var recentChecks: String = ""

    var availability = ""
    var requests = ""
    var pieceLength = 0
    var totalSize = 0.0
    var files: [TorrentFile] = []
    var transferID = -1
    var torrentFormat = ""
    var layout = ""
    var store: GUIStore?

    // The Pieces host can stay mounted across tab changes. Make visibility
    // part of the task identity so a request deferred while hidden can retry.
    var pendingLayoutOwner: Int? {
        guard layout == "pending", let store, !store.libraryWindow.covered else { return nil }
        let _ = (store.fieldChanges.changed_detailTab, store.fieldChanges.changed_selectedTorrentId)
        guard store.state.detailTab == TransferTab.pieces.rawValue,
              store.state.selectedTorrentId == transferID else { return nil }
        let _ = store.fieldChanges.changed_pieceLayout
        return store.state.pieceLayout == "pending" ? transferID : nil
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        // Paths, lengths and padding are immutable for this transfer. Ignore
        // changes to file priorities and progress. Files may arrive later.
        lhs.transferID == rhs.transferID && lhs.pieceCount == rhs.pieceCount &&
        lhs.isDark == rhs.isDark && lhs.recentChecks == rhs.recentChecks &&
        lhs.pieceLength == rhs.pieceLength && lhs.totalSize == rhs.totalSize &&
        lhs.files.count == rhs.files.count && lhs.torrentFormat == rhs.torrentFormat &&
        lhs.store === rhs.store && lhs.layout == rhs.layout &&
        lhs.requests == rhs.requests &&
        lhs.availability == rhs.availability && lhs.data == rhs.data
    }

    func byteRange(_ piece: Int, in index: PieceFileIndex) -> Range<Int>? {
        guard pieceLength > 0, piece >= 0, piece < pieceCount,
              let size = Int(exactly: totalSize), size > 0, index.payload == size,
              piece <= (Int.max - 1) / pieceLength else { return nil }
        let start = piece * pieceLength
        // A padded v1 piece may still cover several files before its zero
        // suffix. Both pure v2 and hybrid files start at piece boundaries.
        if index.hasPadding || torrentFormat == "v2" || torrentFormat == "Hybrid" {
            let span = start..<(start + min(pieceLength, Int.max - start))
            let files = index.matches(span)
            guard let first = files.first, first.start <= start,
                  let last = files.last else { return nil }
            return start..<min(last.end, span.upperBound)
        }
        guard start < size else { return nil }
        return start..<(start + min(pieceLength, size - start))
    }

    private static func byte(_ text: String, at index: Int) -> UInt8? {
        guard index >= 0, index < text.utf8.count else { return nil }
        return text.utf8.withContiguousStorageIfAvailable { $0[index] } ??
            text.utf8.dropFirst(index).first
    }

    var availabilitySource: SwarmAvailability.Source? {
        SwarmAvailability.Source(availability, count: pieceCount, owner: transferID)
    }

    func copies(_ piece: Int) -> Int? { availabilitySource?.copies(piece) }

    func status(_ piece: Int) -> String {
        switch Self.byte(data, at: piece) {
        case 0x30: return "Missing"
        case 0x31: return "Partial"
        case 0x32: return "Received, unverified"
        case 0x33: return "Verified"
        case 0x34: return "Failed"
        case 0x35: return "Check pending"
        case 0x36: return "Verified after peer check"
        default: return "Unknown"
        }
    }

    // Keep a single accessible selection for the canvas, including for
    // very large torrents. Announce the same one-based number as Jump.
    func selectionDescription(_ selected: Int?, activity: PieceActivity, swarm: SwarmAvailability? = nil) -> String {
        guard let piece = selected, (0..<pieceCount).contains(piece) else {
            return "No piece selected"
        }
        var details = ["Piece \(piece + 1) of \(pieceCount)", status(piece)]
        if let source = swarm?.source ?? availabilitySource, let n = source.copies(piece) {
            details.append(source.peers(n, spoken: true))
            if let rarity = swarm?.rarity(n) { details.append(rarity) }
        }
        if let item = activity.records[piece] {
            if let blocks = item.blocks { details.append(blocks) }
            if item.requests > 0 {
                details.append(item.requests == 1 ? "1 request" : "\(item.requests) requests")
            }
        }
        return details.joined(separator: ", ")
    }

    nonisolated static let tileRows = 16

    // MARK: - State Analysis

    struct Breakdown {
        var empty: Int = 0
        var partial: Int = 0
        var complete: Int = 0
        var verified: Int = 0
        var failed: Int = 0
        var pending: Int = 0
        var optimisticVerified: Int = 0

        var downloading: Int { partial + complete }
        var standardVerified: Int { verified - optimisticVerified }

        func segmentWidths(in width: CGFloat) -> [CGFloat] {
            // Reserve room for rare states before drawing the large segments.
            // Otherwise a nearly complete transfer clips the last amber check.
            let counts = [standardVerified, optimisticVerified, pending, downloading, failed, empty]
            var widths = [CGFloat](repeating: 0, count: counts.count)
            let active = counts.indices.filter { counts[$0] > 0 }.sorted { counts[$0] < counts[$1] }
            guard width > 0, !active.isEmpty else { return widths }
            let minimum = min(2, width / CGFloat(active.count))
            var remaining = counts.reduce(0, +)
            var space = width
            for i in active {
                let share = space * (CGFloat(counts[i]) / CGFloat(remaining))
                widths[i] = min(space, max(minimum, share))
                space -= widths[i]
                remaining -= counts[i]
            }
            return widths
        }
    }

    var breakdown: Breakdown {
        data.utf8.withContiguousStorageIfAvailable { analyze($0) } ?? analyze(data.utf8)
    }

    private func analyze<Bytes: Collection>(_ bytes: Bytes) -> Breakdown where Bytes.Element == UInt8 {
        var b = Breakdown()
        for byte in bytes.prefix(max(0, pieceCount)) {
            switch byte {
            case 0x31: b.partial += 1
            case 0x32: b.complete += 1
            case 0x33: b.verified += 1
            case 0x34: b.failed += 1
            case 0x35: b.pending += 1
            case 0x36:
                b.verified += 1
                b.optimisticVerified += 1
            default: break
            }
        }
        // Match the grid if a snapshot is shorter than its metadata.
        b.empty = max(0, pieceCount) - b.downloading - b.verified - b.failed - b.pending
        return b
    }

    // MARK: - Colors

    private var verifiedColor: Color { PiecePalette.verified }
    private var optimisticColor: Color { PiecePalette.optimistic }
    private var pendingColor: Color { PiecePalette.pending }
    private var downloadingColor: Color { PiecePalette.partial }
    private var failedColor: Color { PiecePalette.failed }
    private var emptyColor: Color { isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.09) }

    private var textPrimary: Color { .primary }
    private var textSecondary: Color { .secondary }
    private var textMuted: Color { .secondary }
    private var textSubtle: Color { .secondary }
    private var divider: Color { Color(nsColor: .separatorColor) }
    private var headerBg: Color { .clear }

    // MARK: - Number Formatting

    private static let numFmt: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()

    private func fmt(_ n: Int) -> String {
        Self.numFmt.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    // MARK: - Body

    // Give the one O(pieceCount) scan a separate invalidation boundary.
    // Zoom, hover, selection and live requests should only touch visible tiles.
    private struct Header: View, Equatable {
        let data: String
        let count: Int
        let dark: Bool
        var body: some View {
            PieceMapView(data: data, pieceCount: count, isDark: dark).header
        }
    }

    var body: some View {
        let activity = PieceActivity(requests, pieceCount: pieceCount)
        GeometryReader { area in
            let compact = area.size.height < 370
            VStack(spacing: 0) {
                if !compact { Header(data: data, count: pieceCount, dark: isDark).equatable() }
                Explorer(map: self, activity: activity, compact: compact, narrow: area.size.width < 670)
            }
        }
    }

    private var header: some View {
        let b = breakdown

        return VStack(spacing: 0) {
            // Analytics header
            VStack(spacing: 6) {
                // Every piece has exactly one legend entry. Both verified
                // groups count toward the total below.
                LegendLayout {
                    verificationCells(b)
                    otherCells(b)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Distribution bar
                segmentBar(b)

                // Summary
                HStack(spacing: 0) {
                    Text("\(fmt(b.verified)) of \(fmt(pieceCount))")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(textSecondary)
                    Text(" pieces verified")
                        .font(.system(size: 11))
                        .foregroundColor(textMuted)

                    Spacer()

                    let ratio = pieceCount > 0 ? Double(b.verified) / Double(pieceCount) : 0.0
                    Text(formatPercent(ratio))
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(ratio >= 1.0 ? verifiedColor : textPrimary)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(headerBg)

            Rectangle().fill(divider).frame(height: 1)

        }
    }

    // MARK: - State Indicator

    // Measure one set of labels for both widths. SwiftUI can reuse the same
    // measurements for the split view's sizing probes and live request updates.
    struct LegendLayout: Layout {
        struct Metrics {
            let widths: [CGFloat]
            let idealWidth, rowHeight: CGFloat

            init(_ sizes: [CGSize]) {
                widths = sizes.map(\.width)
                idealWidth = widths.reduce(0, +) + 14 * CGFloat(max(0, widths.count - 1))
                rowHeight = sizes.map(\.height).max() ?? 0
            }

            func size(in width: CGFloat?) -> CGSize {
                let available = max(0, min(width ?? idealWidth, idealWidth))
                return CGSize(width: available, height: available < idealWidth ? rowHeight * 2 + 8 : rowHeight)
            }
        }

        func makeCache(subviews: Subviews) -> Metrics {
            Metrics(subviews.map { $0.sizeThatFits(.unspecified) })
        }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Metrics) -> CGSize {
            cache.size(in: proposal.width)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Metrics) {
            // Narrow panes keep the verified states above the remaining three
            // states, with aligned columns and the same eight-point gaps.
            let wrapped = bounds.width < cache.idealWidth
            let column = max(0, bounds.width - 16) / 3
            var x = bounds.minX
            for i in subviews.indices {
                let width = wrapped ? column : cache.widths[i]
                if wrapped && i == 3 { x = bounds.minX }
                let y = bounds.minY + (wrapped && i >= 3 ? cache.rowHeight + 8 : 0)
                subviews[i].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                                  proposal: ProposedViewSize(width: width, height: cache.rowHeight))
                x += width + (wrapped ? 8 : 14)
            }
        }
    }

    @ViewBuilder private func verificationCells(_ b: Breakdown) -> some View {
        stateCell(color: verifiedColor, label: "Standard", count: b.standardVerified)
            .help("Verified by the standard check, including pieces found on disk.")
        stateCell(color: optimisticColor, label: "Optimistic", count: b.optimisticVerified)
            .help("Verified in the background after peers agreed. An amber outline marks a recent check.")
        stateCell(color: pendingColor, label: "Pending", count: b.pending)
            .help("Solid amber pieces are awaiting the full hash check or disk write. These pieces are unavailable to peers.")
    }

    @ViewBuilder private func otherCells(_ b: Breakdown) -> some View {
        stateCell(color: downloadingColor, label: "Partial", count: b.downloading)
        stateCell(color: failedColor, label: "Failed", count: b.failed)
        stateCell(color: emptyColor, label: "Empty", count: b.empty, bordered: true)
    }

    private func stateCell(color: Color, label: String, count: Int, bordered: Bool = false) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2)
                .fill(color)
                .frame(width: 8, height: 8)
                .overlay(
                    Group {
                        if bordered {
                            RoundedRectangle(cornerRadius: 2)
                                .stroke((isDark ? Color.white : Color.black).opacity(0.18), lineWidth: 0.5)
                        }
                    }
                )

            Text(fmt(count))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundColor(count > 0 ? textPrimary : textSubtle)

            Text(label)
                .font(.system(size: 10))
                .foregroundColor(textMuted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(fmt(count))
    }

    // MARK: - Distribution Bar

    func segmentBar(_ b: Breakdown) -> some View {
        Canvas { context, size in
            let colors = [verifiedColor, optimisticColor, pendingColor, downloadingColor, failedColor]
            var x: CGFloat = 0
            for (color, width) in zip(colors, b.segmentWidths(in: size.width)) where width > 0 {
                let rect = CGRect(x: x, y: 0, width: width, height: size.height)
                context.fill(Path(rect), with: .color(color))
                x += width
            }
        }
        .frame(height: 6)
        .background(isDark ? Color.white.opacity(0.04) : Color.black.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    // MARK: - Piece grid

    // Keep the expensive rounded cells independent of the sparse, fast-moving
    // dots, outlines and keyboard selection. The two canvases share geometry.
    struct CellLayer: View, Equatable {
        let columns: Int
        let cells: [UInt8]
        let colors: [Color]
        let pitch: CGFloat

        func cellRect(_ offset: Int) -> CGRect {
            CGRect(x: CGFloat(offset % columns) * pitch,
                   y: CGFloat(offset / columns) * pitch,
                   width: pitch - 1, height: pitch - 1)
        }

        // Send one texel per piece and repeat one antialiased silhouette.
        // The intermediate image is bounded by the visible columns × tile rows,
        // never the size of the torrent or the display's backing store.
        func raster(in environment: EnvironmentValues) -> CGImage? {
            guard !colors.isEmpty, !cells.isEmpty, (1...16_384).contains(columns),
                  cells.count <= columns * PieceMapView.tileRows,
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            let rows = (cells.count + columns - 1) / columns
            let palette = colors.map { color -> UInt32 in
                let value = color.resolve(in: environment)
                func byte(_ f: Float) -> UInt32 { UInt32((min(1, max(0, f)) * 255).rounded()) }
                let a = value.opacity
                let red = byte(value.red * a), green = byte(value.green * a), blue = byte(value.blue * a)
                return (red | green << 8 | blue << 16 | byte(a) << 24).littleEndian
            }
            // Data zero-fills the unused cells in a short last row.
            var data = Data(count: columns * rows * 4)
            data.withUnsafeMutableBytes { raw in
                for (offset, byte) in cells.enumerated() {
                    let i = Int(byte) - 0x30
                    let pixel = palette[palette.indices.contains(i) ? i : 0]
                    raw.storeBytes(of: pixel, toByteOffset: offset * 4, as: UInt32.self)
                }
            }
            guard let provider = CGDataProvider(data: data as CFData) else { return nil }
            return CGImage(width: columns, height: rows, bitsPerComponent: 8, bitsPerPixel: 32,
                           bytesPerRow: columns * 4, space: space,
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }

        func silhouette(scale: CGFloat) -> CGImage? {
            guard columns > 0, (3...32).contains(pitch), (1...4).contains(scale),
                  let side = Int(exactly: pitch * scale),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let bitmap = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: space,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            // Bitmap coordinates start at the bottom. Leave a one-point gap
            // on the right and bottom to match cellRect and the marker layer.
            bitmap.scaleBy(x: scale, y: scale)
            bitmap.setFillColor(gray: 1, alpha: 1)
            bitmap.addPath(CGPath(roundedRect: cellRect(0).offsetBy(dx: 0, dy: 1),
                                  cornerWidth: 1, cornerHeight: 1, transform: nil))
            bitmap.fillPath()
            return bitmap.makeImage()
        }

        var body: some View {
            Canvas { context, _ in
                guard columns > 0, !cells.isEmpty, !colors.isEmpty else { return }
                let scale = context.environment.displayScale
                if let pixels = raster(in: context.environment), let mask = silhouette(scale: scale) {
                    let bounds = CGRect(x: 0, y: 0, width: CGFloat(columns) * pitch,
                                        height: CGFloat(pixels.height) * pitch)
                    context.draw(Image(decorative: pixels, scale: 1).interpolation(.none), in: bounds)
                    context.blendMode = .destinationIn
                    let tile = Image(decorative: mask, scale: scale).interpolation(.none)
                    context.fill(Path(bounds), with: .tiledImage(tile))
                    return
                }
                // Preserve vector output for fractional pixel pitches.
                var paths = [Path](repeating: Path(), count: colors.count)
                for (offset, byte) in cells.enumerated() {
                    let state = Int(byte) - 0x30
                    let index = paths.indices.contains(state) ? state : 0
                    paths[index].addRoundedRect(in: cellRect(offset), cornerSize: CGSize(width: 1, height: 1))
                }
                for index in paths.indices where !paths[index].isEmpty {
                    context.fill(paths[index], with: .color(colors[index]))
                }
            }
        }
    }

    struct Tile: View, Equatable {
        let backgroundCells: CellLayer
        let recentOffsets: [Int]
        let activeOffsets: [Int]
        let selectedOffset: Int?

        var cells: [UInt8] { backgroundCells.cells }
        var colors: [Color] { backgroundCells.colors }
        var pitch: CGFloat { backgroundCells.pitch }

        var body: some View {
            backgroundCells.equatable().overlay {
                if !recentOffsets.isEmpty || !activeOffsets.isEmpty || selectedOffset != nil {
                    markers
                }
            }
        }

        var markers: some View {
            Canvas { context, _ in
                if !recentOffsets.isEmpty {
                    var outlines = Path()
                    for offset in recentOffsets {
                        outlines.addRoundedRect(in: backgroundCells.cellRect(offset).insetBy(dx: 0.75, dy: 0.75),
                                                cornerSize: CGSize(width: 1, height: 1))
                    }
                    context.stroke(outlines, with: .color(PiecePalette.pending), lineWidth: 1.5)
                }
                if !activeOffsets.isEmpty {
                    var dots = Path()
                    for offset in activeOffsets {
                        let inset = floor(pitch / 4)
                        dots.addEllipse(in: backgroundCells.cellRect(offset).insetBy(dx: inset, dy: inset))
                    }
                    context.stroke(dots, with: .color(.black.opacity(0.65)), lineWidth: 1)
                    context.fill(dots, with: .color(.cyan))
                }
                if let selectedOffset {
                    let ring = Path(backgroundCells.cellRect(selectedOffset).insetBy(dx: 0.5, dy: 0.5))
                    context.stroke(ring, with: .color(.black), lineWidth: 3)
                    context.stroke(ring, with: .color(.white), lineWidth: 1)
                }
            }
        }
    }

    func tile(_ index: Int, columns: Int) -> Tile {
        tile(index, columns: columns, recent: recentCheckIndices(recentChecks, pieceCount: pieceCount),
             activity: PieceActivity(requests, pieceCount: pieceCount))
    }

    func tile(_ index: Int, columns: Int, recent: [Int], activity: PieceActivity,
              layer: PieceLayer = .state, pitch: CGFloat = 8, rows: Int = tileRows,
              selected: Int? = nil, swarm: SwarmAvailability? = nil) -> Tile {
        let capacity = columns * rows
        let start = index * capacity
        let count = min(capacity, max(0, pieceCount - start))
        // Copy only requested bytes. Old visible tiles must not retain earlier
        // versions of a multi-megabyte map after a single piece changes.
        var cells: [UInt8]
        if layer == .requests {
            cells = [UInt8](repeating: 0x30, count: count)
        } else if layer == .availability {
            cells = swarm?.cells(in: start..<(start + count)) ?? []
        } else {
            cells = data.utf8.withContiguousStorageIfAvailable { bytes in
                let lower = min(start, bytes.count)
                let upper = min(start + count, bytes.count)
                return Array(bytes[lower..<upper])
            } ?? Array(data.utf8.dropFirst(start).prefix(count))
            if cells.count < count {
                cells.append(contentsOf: repeatElement(0x30, count: count - cells.count))
            }
        }

        // Keep equality local to this tile. A highlight elsewhere should
        // never invalidate an otherwise unchanged canvas.
        let offsets = layer == .state ? recent.compactMap { piece -> Int? in
            let offset = piece - start
            guard cells.indices.contains(offset), cells[offset] == 0x36 else { return nil }
            return offset
        } : []
        var active: [Int] = []
        if layer != .availability {
            for i in activity.active where i >= start {
                if i >= start + count { break }
                if layer == .state {
                    active.append(i - start)
                } else {
                    cells[i - start] = PieceLayer.requestBand(activity.records[i]?.requests ?? 0)
                }
            }
        }
        let colors = layer == .state
            ? [emptyColor, downloadingColor, downloadingColor, verifiedColor,
               failedColor, pendingColor, optimisticColor]
            : layer.palette(dark: isDark)
        let selection = selected.flatMap { cells.indices.contains($0 - start) ? $0 - start : nil }
        let background = CellLayer(columns: columns, cells: cells, colors: colors, pitch: pitch)
        return Tile(backgroundCells: background, recentOffsets: offsets,
                    activeOffsets: active, selectedOffset: selection)
    }

    func automaticPitch(in viewport: CGSize) -> CGFloat {
        // Make small transfers easy to point at. Large maps keep their
        // normal density and scroll instead of shrinking below 8 points.
        guard pieceCount > 0 else { return 8 }
        for size: CGFloat in [24, 20, 16, 12, 10] {
            let columns = floor(viewport.width / size)
            let rows = floor(viewport.height / size)
            if columns > 0 && rows > 0 && rows * columns >= CGFloat(pieceCount) { return size }
        }
        return 8
    }

    func gridColumns(in viewport: CGSize, pitch: CGFloat = 8) -> Int {
        let full = max(1, Int(viewport.width / pitch))
        let rows = (max(0, pieceCount) + full - 1) / full
        guard CGFloat(rows) * pitch > viewport.height else { return full }
        // GeometryReader measures outside the scroll view. A permanent
        // scrollbar takes space from the canvas. An overlay can cover it.
        let gutter = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        return max(1, Int((viewport.width - gutter) / pitch))
    }

    func visibleGrid(in viewport: CGSize, pitch: CGFloat) -> Grid? {
        let cell = pitch == 0 ? automaticPitch(in: viewport) : pitch
        // A split view probes the minimum layout with zero or near-zero
        // dimensions. Don't hand the lazy stack one tile ID per piece there.
        guard viewport.width >= cell, viewport.height >= cell else { return nil }
        return Grid(count: pieceCount, columns: gridColumns(in: viewport, pitch: cell),
                    pitch: cell, height: viewport.height)
    }

    struct Grid {
        let count, columns, rows, rowsPerTile: Int
        let pitch: CGFloat
        var capacity: Int { columns * rowsPerTile }
        var tileCount: Int { (rows + rowsPerTile - 1) / rowsPerTile }

        init(count: Int, columns: Int, pitch: CGFloat, height: CGFloat) {
            self.columns = columns
            self.count = max(0, count)
            self.pitch = pitch
            rows = (self.count + columns - 1) / columns
            // A jump centers a tile. Keep even the zoomed tile in view.
            rowsPerTile = min(PieceMapView.tileRows, max(1, Int(height / pitch) - 1))
        }

        func piece(in tile: Int, at point: CGPoint) -> Int? {
            guard tile >= 0, tile < tileCount, point.x >= 0, point.y >= 0,
                  point.x < CGFloat(columns) * pitch, point.y < CGFloat(rowsPerTile) * pitch else { return nil }
            let index = tile * capacity + Int(point.y / pitch) * columns + Int(point.x / pitch)
            return index < count ? index : nil
        }
    }

    // Zoom and layer are display preferences. A pin and hover are meaningful
    // only on the owning torrent, even before SwiftUI delivers onChange.
    struct Target: Equatable {
        let owner: Int
        let piece: Int

        func index(on owner: Int, count: Int) -> Int? {
            self.owner == owner && piece >= 0 && piece < count ? piece : nil
        }
    }

    struct Navigation: Equatable {
        var layer = PieceLayer.state
        var pitch: CGFloat = 0
        var pin: Target?
        var jump = 0

        mutating func switchTransfer() {
            pin = nil
        }

        mutating func select(_ piece: Int?, on owner: Int, reveal: Bool, unavailable: Bool) {
            pin = piece.map { Target(owner: owner, piece: $0) }
            if reveal {
                if unavailable { layer = .state }
                jump += 1
            }
        }
    }

    // Hover updates the inspector and availability tooltip independently of
    // the canvas, selection and map controls.
    @Observable fileprivate final class Pointer {
        private(set) var preview: Target?
        func show(_ target: Target?) {
            if preview != target { preview = target }
        }
    }

    private struct GridHelp: ViewModifier {
        let swarm: SwarmAvailability?
        let pointer: Pointer

        private var tooltip: String {
            guard let swarm else { return "Hover for piece information or click to pin it." }
            return swarm.tooltip(pointer.preview?.index(on: swarm.source.owner, count: swarm.source.count))
        }

        func body(content: Content) -> some View { content.help(tooltip) }
    }

    struct AvailabilityLegend: View {
        let swarm: SwarmAvailability
        let dark: Bool

        var body: some View {
            let colors = PieceLayer.availability.palette(dark: dark)
            LegendLayout {
                Text("Peer copies")
                    .foregroundStyle(.secondary)
                    .help(swarm.explanation)
                    .accessibilityHint(swarm.explanation)
                ForEach(swarm.bands, id: \.tone) { band in
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(colors[band.tone]).frame(width: 8, height: 8)
                        Text(band.label).monospacedDigit().minimumScaleFactor(0.65)
                    }
                    .help(swarm.description(of: band))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(swarm.description(of: band))
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private struct Explorer: View {
        let map: PieceMapView
        let activity: PieceActivity
        let compact: Bool
        let narrow: Bool
        @MapState private var showingCounts = false
        @MapState private var pointer = Pointer()
        @MapState private var navigation = Navigation()
        @MapState private var scales = SwarmAvailability.Cache()
        @FocusState private var gridFocused: Bool

        private var layer: PieceLayer { navigation.layer }
        private var pitch: CGFloat { navigation.pitch }
        private var selected: Int? {
            navigation.pin?.index(on: map.transferID, count: map.pieceCount)
        }

        private var frame: SwarmAvailability.Cache.Frame? {
            layer == .availability ? scales.frame(for: map.availabilitySource) : nil
        }

        private var swarm: SwarmAvailability? { frame?.scale }
        private var unavailable: Bool { layer == .availability && swarm == nil }

        private func select(_ piece: Int?, reveal: Bool = false) {
            pointer.show(nil)
            navigation.select(piece, on: map.transferID, reveal: reveal, unavailable: unavailable)
            if piece != nil { gridFocused = true }
        }

        // Native picker layout depends only on these two preferences. Don't
        // rebuild the controls for a new tile, peer request or selection.
        private struct Pickers: View {
            @Binding var layer: PieceLayer
            @Binding var pitch: CGFloat

            var body: some View {
                HStack(spacing: 8) {
                    Picker("Map layer", selection: $layer) {
                        ForEach(PieceLayer.allCases, id: \.self) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    Spacer(minLength: 0)
                    Picker("Zoom", selection: $pitch) {
                        Text("Auto").tag(CGFloat.zero)
                        Text("75%").tag(CGFloat(6))
                        Text("100%").tag(CGFloat(8))
                        Text("150%").tag(CGFloat(12))
                        Text("200%").tag(CGFloat(16))
                        Text("300%").tag(CGFloat(24))
                    }
                    .labelsHidden()
                    .frame(width: 69)
                    .help("Zoom the piece grid")
                }
            }
        }

        private var counts: some View {
            Button {
                showingCounts.toggle()
            } label: {
                Label("Piece Summary", systemImage: "chart.bar.xaxis")
            }
            .help("Piece counts, verification and color key")
            .popover(isPresented: $showingCounts) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Piece Summary").font(.headline).padding(.horizontal, 14)
                    Header(data: map.data, count: map.pieceCount, dark: map.isDark)
                }
                .padding(.top, 14)
                .frame(width: 364)
                .neutralInitialFocus()
            }
        }

        private var controls: some View {
            VStack(spacing: 5) {
                let layout = narrow ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    Pickers(layer: $navigation.layer, pitch: $navigation.pitch)
                    HStack(spacing: 8) {
                        JumpField(owner: map.transferID, count: map.pieceCount) { select($0, reveal: true) }
                        if narrow { Spacer(minLength: 0) }
                        Button {
                            select(activity.next(after: selected), reveal: true)
                        } label: {
                            Label("Next Active", systemImage: "scope")
                        }
                        .disabled(activity.active.isEmpty)
                        .help("Jump to the next piece with outstanding block requests, wrapping to the first")
                        if compact {
                            if narrow { counts.labelStyle(.iconOnly) }
                            else { counts.labelStyle(.titleOnly) }
                        }
                    }
                    .fixedSize(horizontal: !narrow, vertical: false)
                }
                legend
            }
            .font(.caption)
            .controlSize(.small)
            .lineLimit(1)
        }

        @ViewBuilder private var legend: some View {
            if layer == .state {
                HStack(spacing: 5) {
                    Circle().fill(Color.cyan).frame(width: 6, height: 6)
                    Text("\(activity.active.count) active")
                        .help("Cyan dots mark pieces with outstanding requests.")
                    Spacer(minLength: 0)
                    Text("Arrow keys move the selection").foregroundStyle(.secondary)
                }
            } else if layer == .availability {
                if let swarm { AvailabilityLegend(swarm: swarm, dark: map.isDark) }
            } else {
                let colors = layer.palette(dark: map.isDark)
                let labels = ["0", "1", "2–3", "4–7", "8+"]
                HStack(spacing: 9) {
                    Text("In flight")
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    ForEach(labels.indices, id: \.self) { i in
                        HStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(colors[i]).frame(width: 8, height: 8)
                            Text(labels[i])
                        }
                    }
                }
                .help("Block requests in flight for each piece.")
            }
        }

        private func canvas(_ index: Int, grid: Grid, recent: [Int]) -> some View {
            let height = CGFloat(min(grid.rowsPerTile, grid.rows - index * grid.rowsPerTile)) * grid.pitch
            return map.tile(index, columns: grid.columns, recent: recent, activity: activity,
                            layer: layer, pitch: grid.pitch, rows: grid.rowsPerTile, selected: selected, swarm: swarm)
                .equatable()
                .frame(height: height)
                .contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .local) { point in
                    select(grid.piece(in: index, at: point))
                }
                .onContinuousHover { phase in
                    guard selected == nil || layer == .availability else { return }
                    switch phase {
                    case .active(let point):
                        pointer.show(grid.piece(in: index, at: point).map {
                            Target(owner: map.transferID, piece: $0)
                        })
                    case .ended: pointer.show(nil)
                    }
                }
        }

        private func tiles(grid: Grid, recent: [Int]) -> some View {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(0..<grid.tileCount, id: \.self) { index in
                            canvas(index, grid: grid, recent: recent)
                        }
                    }
                }
                .focusable()
                .focused($gridFocused)
                .modifier(GridHelp(swarm: swarm, pointer: pointer))
                .accessibilityLabel(layer == .availability ? "Piece availability grid" : "Piece grid")
                .accessibilityValue(map.selectionDescription(selected, activity: activity, swarm: swarm))
                .accessibilityAdjustableAction { direction in
                    guard grid.count > 0 else { return }
                    switch direction {
                    case .increment: select(min(grid.count - 1, (selected ?? -1) + 1), reveal: true)
                    case .decrement: select(max(0, (selected ?? grid.count) - 1), reveal: true)
                    @unknown default: break
                    }
                }
                .accessibilityHint("Use arrow keys to select a piece, or enter its number in the jump field.")
                .onMoveCommand { direction in
                    let step: Int
                    switch direction {
                    case .left: step = -1
                    case .right: step = 1
                    case .up: step = -grid.columns
                    case .down: step = grid.columns
                    default: return
                    }
                    if grid.count > 0 {
                        let next = selected.map { min(grid.count - 1, max(0, $0 + step)) } ?? 0
                        select(next, reveal: true)
                    }
                }
                .onExitCommand { select(nil) }
                .onChange(of: map.transferID) { _, _ in
                    if grid.tileCount > 0 { reader.scrollTo(0, anchor: .top) }
                }
                .onChange(of: navigation.jump, initial: true) { _, _ in
                    if let selected { reader.scrollTo(selected / grid.capacity, anchor: .center) }
                }
                .onChange(of: grid.capacity) { _, _ in
                    pointer.show(nil)
                    if let selected { reader.scrollTo(selected / grid.capacity, anchor: .center) }
                }
            }
        }

        var body: some View {
            let recent = recentCheckIndices(map.recentChecks, pieceCount: map.pieceCount)
            let source = map.availabilitySource
            VStack(spacing: compact ? 4 : 8) {
                controls
                // Retain the grid, scroll position and keyboard focus while
                // waiting for an initial availability frame.
                GeometryReader { geo in
                    if let grid = map.visibleGrid(in: geo.size, pitch: pitch) {
                        tiles(grid: grid, recent: recent)
                            .onChange(of: grid.pitch) { _, _ in pointer.show(nil) }
                    }
                }
                .allowsHitTesting(!unavailable)
                .accessibilityHidden(unavailable)
                .overlay {
                    if unavailable {
                        Text(source != nil && frame == nil ? "Preparing availability…" : "No peer availability data yet.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Divider()
                Inspector(map: map, activity: activity, pointer: pointer, selected: selected,
                          swarm: swarm, compact: compact) { select(nil) }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, compact ? 5 : 9)
            .onChange(of: source, initial: true) { _, next in
                scales.update(next, visible: layer == .availability)
            }
            .onDisappear { scales.cancel() }
            .onChange(of: layer) { _, _ in
                if layer == .availability { scales.update(source, visible: true) }
                pointer.show(nil)
                if selected != nil { navigation.jump += 1 }
            }
            .onChange(of: map.transferID) { _, _ in
                if gridFocused { gridFocused = false }
                pointer.show(nil)
                if navigation.pin != nil { navigation.switchTransfer() }
            }
            .onChange(of: pitch) { _, _ in pointer.show(nil) }
            .onChange(of: map.pieceCount) { _, count in
                if let pin = navigation.pin, pin.index(on: map.transferID, count: count) == nil { select(nil) }
            }
        }
    }

    // Changing the identity of a native text field forces a costly teardown and
    // new layout of the split view. Retain the control, discard only its draft.
    struct JumpDraft {
        let owner: Int
        let text: String

        func target(on owner: Int, count: Int) -> Int? {
            guard self.owner == owner, let value = Int(text.trimmingCharacters(in: .whitespaces)),
                  value > 0 && value <= count else { return nil }
            return value - 1
        }
    }

    private struct JumpField: View {
        let owner: Int
        let count: Int
        let go: (Int) -> Void
        @MapState private var draft: JumpDraft?
        @FocusState private var editing: Bool

        private var text: Binding<String> {
            Binding(get: { draft?.owner == owner ? draft?.text ?? "" : "" },
                    set: { draft = JumpDraft(owner: owner, text: $0) })
        }

        var body: some View {
            let target = draft?.target(on: owner, count: count)
            HStack(spacing: 5) {
                TextField("Piece #", text: text)
                    .focused($editing)
                    .frame(width: 85)
                    .foregroundStyle(text.wrappedValue.isEmpty || target != nil ? Color.primary : .red)
                    .onSubmit { if let target { go(target) } }
                Button("Go") { if let target { go(target) } }
                    .disabled(target == nil)
            }
            .onChange(of: owner) { _, _ in
                if editing { editing = false }
                if draft != nil { draft = nil }
            }
            .help("Enter a piece number from 1 to \(count.formatted())")
        }
    }

    // MARK: - Inspector

    private struct Inspector: View {
        let map: PieceMapView
        let activity: PieceActivity
        let pointer: Pointer
        let selected: Int?
        let swarm: SwarmAvailability?
        var compact = false
        let clear: () -> Void
        @StateObject private var cache = PieceFileIndex.Cache()
        @MapState private var showDetails = false
        @MapState private var decoded: (owner: Int, index: PieceFileIndex)?

        private var layoutOwner: Int? { map.layout.first == "[" ? map.transferID : nil }

        private var files: PieceFileIndex {
            if let decoded, decoded.owner == layoutOwner { return decoded.index }
            return cache.index(for: map.files, on: map.transferID)
        }

        private func availability(_ piece: Int) -> String? {
            guard let source = swarm?.source ?? map.availabilitySource, let copies = source.copies(piece) else { return nil }
            let count = source.peers(copies)
            if let rarity = swarm?.rarity(copies) { return "\(count) · \(rarity)" }
            return count
        }

        private func summary(_ piece: Int) -> String {
            let item = activity.records[piece]
            var summary = [String]()
            if let copies = availability(piece) { summary.append(copies) }
            if let blocks = item?.blocks { summary.append(blocks) }
            if let n = item?.requests, n > 0 { summary.append(n == 1 ? "1 request" : "\(n) requests") }
            if let ms = item?.verificationMs { summary.append(String(format: "%.1f ms", ms)) }
            if let bytes = map.byteRange(piece, in: files) { summary.append(formatBytes(Double(bytes.count))) }
            return summary.joined(separator: " · ")
        }

        @ViewBuilder private func details(_ piece: Int) -> some View {
            let item = activity.records[piece]
            VStack(alignment: .leading, spacing: 9) {
                Text("Piece \(piece + 1)").font(.headline)
                LabeledContent("Status", value: map.status(piece))
                if let range = map.byteRange(piece, in: files) {
                    LabeledContent("Length", value: formatBytes(Double(range.count)))
                    LabeledContent("Byte offsets", value: "\(range.lowerBound.formatted())–\((range.upperBound - 1).formatted())")
                        .help("Zero-based offsets in the torrent layout, including gaps between aligned files.")
                }
                if let copies = availability(piece) {
                    LabeledContent("Availability", value: copies)
                }
                if let item {
                    Divider()
                    if let blocks = item.blocks, let done = item.received, let total = item.total {
                        ProgressView(value: Double(done), total: Double(total)) {
                            Text(blocks + " received")
                        }
                    }
                    LabeledContent("Requests in flight", value: item.requests.formatted())
                    if let time = item.verificationMs {
                        LabeledContent("Hash and write", value: String(format: "%.2f ms", time))
                    }
                    let requesters = item.requesters, contributors = item.contributors
                    if !requesters.isEmpty {
                        peerList("Requested from", labels: requesters)
                    }
                    if !contributors.isEmpty {
                        peerList("Contributing peers", labels: contributors)
                    }
                }
                if let range = map.byteRange(piece, in: files) {
                    let matches = files.matches(range)
                    if !matches.isEmpty {
                        Divider()
                        Text(matches.count == 1 ? "File" : "Files (\(matches.count))").fontWeight(.medium)
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(matches.indices, id: \.self) { i in
                                    Text(matches[i].path)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 95)
                    }
                }
                Text("Block, peer and timing details are available for active or recently checked pieces.")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            }
            .font(.callout)
            .monospacedDigit()
            .textSelection(.enabled)
            .lineLimit(nil)
            .padding(16)
            .frame(width: 300)
        }

        private func peerList(_ title: String, labels: [String]) -> some View {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                Text(labels.joined(separator: " · "))
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(4)
                    .help(labels.joined(separator: "\n"))
            }
        }

        var body: some View {
            HStack(spacing: 8) {
                if let piece = selected ?? pointer.preview?.index(on: map.transferID, count: map.pieceCount) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Piece \(piece + 1) · \(map.status(piece))")
                            .fontWeight(.medium)
                        Text(summary(piece)).foregroundStyle(.secondary)
                            .help(map.selectionDescription(piece, activity: activity, swarm: swarm))
                        if !compact, let range = map.byteRange(piece, in: files),
                           let first = files.matches(range).first {
                            Text(first.path).truncationMode(.middle).foregroundStyle(.secondary)
                                .help(first.path)
                        }
                    }
                    .lineLimit(1)
                    .monospacedDigit()
                    .task(id: map.pendingLayoutOwner) {
                        guard !Task.isCancelled, map.pendingLayoutOwner != nil, let store = map.store else { return }
                        store.send(.readPieceLayout)
                    }
                    Spacer(minLength: 0)
                    if selected != nil {
                        Button("Details") { showDetails = true }
                            .popover(isPresented: $showDetails) { details(piece).neutralInitialFocus() }
                        Button { clear() } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help("Clear selection")
                            .accessibilityLabel("Clear selection")
                    }
                } else if let swarm {
                    Text(swarm.summary).foregroundStyle(.secondary).lineLimit(2)
                        .help(swarm.explanation)
                } else {
                    Text("Hover for piece information or click to pin it.")
                        .foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .font(.system(size: 11))
            .controlSize(.small)
            .frame(maxWidth: .infinity, minHeight: compact ? 30 : 46, alignment: .leading)
            .task(id: layoutOwner) {
                guard let owner = layoutOwner else {
                    if decoded != nil { decoded = nil }
                    return
                }
                guard let index = await PieceFileIndex.decode(map.layout), !Task.isCancelled else { return }
                decoded = (owner, index)
            }
            .onChange(of: map.transferID) { _, owner in
                if showDetails { showDetails = false }
                cache.discardUnlessOwned(by: owner)
            }
        }
    }
}
