import Foundation

/// Some HEVC files carry the decoder configuration in the sample description
/// but declare it as hev1. On affected systems AVFoundation plays only sound.
/// Inspect the box hierarchy only after native decoding failed. Skip media
/// data by length, even when the movie atom is at the end of a large file.
@MainActor
final class MP4VideoCompatibility {
    typealias Reader = (Range<Int>) async throws -> Data
    private let read: Reader
    private var boxesLeft = 512
    private var offsets: [Int] = []

    init(read: @escaping Reader) { self.read = read }

    func videoEntryOffsets(size: Int) async throws -> [Int] {
        guard size >= 8 else { return [] }
        try await scan(0..<size, level: 0)
        return offsets
    }

    private static let path = ["moov", "trak", "mdia", "minf", "stbl", "stsd", "hev1", "hvcC"]

    private func scan(_ bounds: Range<Int>, level: Int, entries: Int? = nil,
                      videoEntry: Int? = nil) async throws {
        var start = bounds.lowerBound
        var remaining = entries
        while bounds.upperBound - start >= 8, remaining != 0 {
            try Task.checkCancellation()
            guard boxesLeft > 0 else { throw URLError(.cannotParseResponse) }
            boxesLeft -= 1
            let header = try await read(start..<start + 8)
            guard header.count == 8 else { throw URLError(.badServerResponse) }
            let type = String(decoding: header.suffix(4), as: UTF8.self)
            var size = header.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            var payload = start + 8
            if size == 1 {
                guard bounds.upperBound - payload >= 8 else { return }
                let extended = try await read(payload..<payload + 8)
                guard extended.count == 8, let value = Int(exactly:
                    extended.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }) else { return }
                size = value
                payload += 8
            } else if size == 0 {
                size = bounds.upperBound - start
            }
            guard size >= payload - start, size <= bounds.upperBound - start else { return }
            let end = start + size
            if type == Self.path[level] {
                switch type {
                case "stsd":
                    guard end - payload >= 8 else { return }
                    let table = try await read(payload..<payload + 8)
                    guard table.count == 8, table.first == 0 else { return }
                    let count = table.suffix(4).reduce(0) { ($0 << 8) | Int($1) }
                    try await scan(payload + 8..<end, level: level + 1, entries: count)
                case "hev1":
                    // A VisualSampleEntry has 78 bytes before its extensions.
                    if end - payload >= 78 {
                        try await scan(payload + 78..<end, level: level + 1, videoEntry: start + 4)
                    }
                case "hvcC":
                    if let videoEntry, (23...65_536).contains(end - payload),
                       Self.hasParameterSets(try await read(payload..<end)) {
                        offsets.append(videoEntry)
                    }
                    return
                default:
                    try await scan(payload..<end, level: level + 1)
                    if level == 0 { return }
                }
            }
            if let count = remaining { remaining = count - 1 }
            start = end
        }
    }

    /// An in-band-only stream cannot be treated as hvc1. Require complete
    /// arrays with actual VPS, SPS and PPS units in the configuration record.
    static func hasParameterSets(_ configuration: Data) -> Bool {
        let bytes = [UInt8](configuration)
        guard bytes.count >= 23, bytes[0] == 1 else { return false }
        var position = 23, mask = 0
        for _ in 0..<bytes[22] {
            guard bytes.count - position >= 3 else { return false }
            let type = Int(bytes[position] & 63)
            let count = Int(bytes[position + 1]) << 8 | Int(bytes[position + 2])
            position += 3
            for _ in 0..<count {
                guard bytes.count - position >= 2 else { return false }
                let length = Int(bytes[position]) << 8 | Int(bytes[position + 1])
                position += 2
                guard length > 2, length <= bytes.count - position,
                      Int((bytes[position] >> 1) & 63) == type else { return false }
                if (32...34).contains(type) { mask |= 1 << (type - 32) }
                position += length
            }
        }
        return position == bytes.count && mask == 7
    }

    /// Change only the verified sample entry's four-character code in the
    /// copy delivered to AVFoundation. Reads can split the code at any byte.
    static func adapt(_ bytes: Data, at start: Int, offsets: [Int]) throws -> Data {
        var result = bytes
        for position in offsets where position < start + bytes.count && position + 4 > start {
            let original = Array("hev1".utf8), replacement = Array("hvc1".utf8)
            for i in 0..<4 {
                let index = position + i - start
                guard (0..<bytes.count).contains(index) else { continue }
                guard bytes[bytes.startIndex + index] == original[i] else { throw URLError(.badServerResponse) }
                result[result.startIndex + index] = replacement[i]
            }
        }
        return result
    }
}
