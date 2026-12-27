import Foundation
import os

/// A receipt belongs to one store and advances only when an entire patch
/// commits. On a gap the next poll echoes the previous value. The bridge
/// answers with all rows and sets the high bit so a fresh store can restart.
enum SwellRowReceipt {
    static func accept(_ header: UInt16, into receipt: inout UInt16) -> Bool {
        guard header != 0 else { return true }  // No rows or an older bridge.
        let revision = header & 0x7fff
        let next: UInt16 = receipt == 0x7fff ? 1 : receipt + 1
        guard revision != 0, revision == next || header & 0x8000 != 0 else { return false }
        receipt = revision
        return true
    }
}

/// One validated array transition. Holding the snapshots keeps both backing
/// buffers immutable. A skipped frame, unrelated store, append or editor write
/// fails the identity test and the projection falls back to a normal read.
enum LibraryRowTransition {
    private struct Change: Sendable {
        let before, after: [Torrent]
        let offsets: [Int]
    }

    private static let latest = OSAllocatedUnfairLock<Change?>(initialState: nil)

    static func clear() {
        latest.withLock { $0 = nil }
    }

    static func record(from before: [Torrent], to after: [Torrent], indices: [Int]) {
        guard before.count == after.count, !indices.isEmpty, indices.count < before.count else {
            clear()
            return
        }
        var prior = -1
        for i in indices {
            guard i > prior, i < before.count, before[i].id == after[i].id else {
                clear()
                return
            }
            prior = i
        }
        latest.withLock { $0 = Change(before: before, after: after, offsets: indices) }
    }

    static func changedOffsets(from before: [Torrent], to after: [Torrent]) -> [Int]? {
        latest.withLock { change in
            guard let change, LibraryIndex.sharesStorage(change.before, before),
                  LibraryIndex.sharesStorage(change.after, after) else { return nil }
            return change.offsets
        }
    }
}

private struct LibraryIndexedRows: Decodable {
    let previousCount: Int
    let indices: [Int]
    let items: [Torrent]
}

private struct LibraryAppendedRows: Decodable {
    let previousCount, removeFirst: Int
    let items: [Torrent]
}

/// The generated array receiver picks this overload for Torrent only. Retain
/// full validation and keep the already decoded indices for view projections.
func guiBridgeApplyArrayUpdate(_ array: inout [Torrent], valueType: UInt8, payload: Data) -> Bool {
    switch valueType {
    case guiBridgeValueTypeIndexedArrayUpdate:
        guard let update = try? JSONDecoder().decode(LibraryIndexedRows.self, from: payload),
              update.previousCount == array.count, !update.indices.isEmpty,
              update.indices.count == update.items.count else { return false }
        var previous = -1
        for (i, row) in zip(update.indices, update.items) {
            guard i > previous, i < array.count, row.id == array[i].id else { return false }
            previous = i
        }
        let before = array
        for (index, item) in zip(update.indices, update.items) { array[index] = item }
        LibraryRowTransition.record(from: before, to: array, indices: update.indices)
    case guiBridgeValueTypeArrayUpdate:
        guard let update = try? JSONDecoder().decode(LibraryAppendedRows.self, from: payload),
              update.previousCount == array.count,
              (0...array.count).contains(update.removeFirst) else { return false }
        var last = update.removeFirst < array.count ? array.last!.id : -1
        for item in update.items {
            guard item.id > last else { return false }
            last = item.id
        }
        LibraryRowTransition.clear()
        if update.removeFirst > 0 { array.removeFirst(update.removeFirst) }
        array.append(contentsOf: update.items)
    default: return false
    }
    return true
}

/// A sparse, schema-checked snapshot of whole rows. Only the generated
/// receiver opts into this representation. The cursor never outlives the
/// payload's withUnsafeBytes scope, and invalid frames publish no rows.
struct SwellRowReader {
    enum Invalid: Error { case frame }

    private let bytes: UnsafeRawBufferPointer
    private var cursor = 0
    private var low: UInt64 = 0
    private var high: UInt64 = 0
    private var remaining: Int { bytes.count - cursor }

    @inline(__always) private mutating func byte() throws -> UInt8 {
        guard remaining >= 1 else { throw Invalid.frame }
        defer { cursor += 1 }
        return bytes[cursor]
    }

    @inline(__always) private mutating func count() throws -> Int {
        guard remaining >= 4 else { throw Invalid.frame }
        defer { cursor += 4 }
        return Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)))
    }

    @inline(__always) private mutating func word() throws -> UInt64 {
        guard remaining >= 8 else { throw Invalid.frame }
        defer { cursor += 8 }
        return UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: cursor, as: UInt64.self))
    }

    mutating func readString() throws -> String {
        let n = try count()
        guard n <= remaining else { throw Invalid.frame }
        defer { cursor += n }
        let slice = UnsafeRawBufferPointer(rebasing: bytes[cursor..<(cursor + n)])
        // Peer client IDs and filesystem names can contain non-UTF8 bytes.
        return String(decoding: slice, as: UTF8.self)
    }

    mutating func readInt() throws -> Int {
        guard let value = Int(exactly: Int64(bitPattern: try word())) else { throw Invalid.frame }
        return value
    }

    mutating func readDouble() throws -> Double {
        let value = Double(bitPattern: try word())
        guard value.isFinite else { throw Invalid.frame }
        return value
    }

    @inline(__always) mutating func field() throws -> UInt8? {
        let tag = try byte()
        // The first field is always present, even for an empty string or
        // file zero. The remaining fields may occur in any order, once.
        guard tag < 128, low != 0 || tag == 1 else { throw Invalid.frame }
        if tag == 0 {
            low = 0
            high = 0
            return nil
        }
        let mask: UInt64 = 1 &<< tag
        if tag < 64 {
            guard low & mask == 0 else { throw Invalid.frame }
            low |= mask
        } else {
            guard high & mask == 0 else { throw Invalid.frame }
            high |= mask
        }
        return tag
    }

    static func apply<Element>(
        _ array: inout [Element], payload: Data, schema: UInt32,
        decode: (inout SwellRowReader) throws -> Element,
        identity: ((Element) -> Int)? = nil,
        transition: (([Element], [Element], [Int]) -> Void)? = nil
    ) -> Bool {
        do {
            return try payload.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
                var reader = SwellRowReader(bytes: bytes)
                guard try reader.count() == Int(schema) else { throw Invalid.frame }
                let mode = try reader.byte()
                let previous = try reader.count()
                let length = try reader.count()
                // Minimum item = first string tag, 32-bit length, terminator.
                guard mode <= 2, previous == (mode == 0 ? 0 : array.count),
                      mode == 0 || length > 0, mode != 2 || length <= previous,
                      length <= reader.remaining / (mode == 2 ? 10 : 6) else { throw Invalid.frame }
                var indices = [Int]()
                var rows = [Element]()
                rows.reserveCapacity(min(10_000, length))
                if mode == 2 { indices.reserveCapacity(min(10_000, length)) }
                var previousID = -1
                if mode == 1, let identity, let last = array.last { previousID = identity(last) }
                for _ in 0..<length {
                    if mode == 2 {
                        let index = try reader.count()
                        guard index < previous && index > (indices.last ?? -1) else { throw Invalid.frame }
                        indices.append(index)
                    }
                    let row = try decode(&reader)
                    if let identity {
                        let id = identity(row)
                        guard id > previousID, mode != 2 || identity(array[indices.last!]) == id else {
                            throw Invalid.frame
                        }
                        previousID = id
                    }
                    rows.append(row)
                }
                guard reader.remaining == 0 else { throw Invalid.frame }
                if mode == 2 {
                    let before = transition == nil ? [] : array
                    for i in indices.indices { array[indices[i]] = rows[i] }
                    transition?(before, array, indices)
                } else {
                    if transition != nil { LibraryRowTransition.clear() }
                    if mode == 0 { array = rows }
                    else { array.append(contentsOf: rows) }
                }
                return true
            }
        } catch {
            return false
        }
    }
}
