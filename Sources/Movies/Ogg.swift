// Movies/Ogg.swift
// Ogg files, in which packets are cut into pages.

internal import MediaBits

/// The packets of the first sound in an Ogg file, each in one piece.
public struct OggFile: Sendable {
    /// All packets, one after the other.
    public private(set) var data: [UInt8] = []
    public private(set) var packets: [Range<Int>] = []
    /// What some packets say about the time when they end, which is counted by the coder.
    public private(set) var times: [(packet: Int, time: Int)] = []
    /// Where another stream begins, that follows the one before it.
    public private(set) var starts: [Int] = []

    /// Nothing if it isn't such a file.
    public init?(_ d: borrowing Span<UInt8>) {
        guard d.count > 58, d[0] == 0x4F, d[1] == 0x67, d[2] == 0x67, d[3] == 0x53 else { return nil }
        let d = d.bytes
        func byte(_ i: Int) -> Int { Int(d.load(fromByteOffset: i, as: UInt8.self)) }
        data.reserveCapacity(d.byteCount)
        var i = 0, stream: UInt32?, from = 0, isOpen = false, page = -1
        while i + 27 <= d.byteCount {
            // Something else in between is skipped.
            guard d.load(fromByteOffset: i, as: UInt32.self, .bigEndian) == 0x4F67_6753 else { i += 1; continue }
            let flags = byte(i + 5), time = Int(d.load(fromByteOffset: i + 6, as: Int64.self, .littleEndian)), number = d.load(fromByteOffset: i + 14, as: UInt32.self, .littleEndian)
            let order = Int(d.load(fromByteOffset: i + 18, as: UInt32.self, .littleEndian)), n = byte(i + 26)
            var at = i + 27 + n
            guard at <= d.byteCount else { break }
            let isFirst = flags & 2 != 0
            if isFirst, stream == nil || !packets.isEmpty, Self.isSound(d, at) { stream = number; starts.append(packets.count); isOpen = false; data.removeSubrange(from...); page = order - 1 }
            let segments = i + 27
            defer { i = at }
            guard number == stream else { for k in 0..<n { at += byte(segments + k) }; continue }
            // What was begun goes on only if nothing is missing between the pages.
            if isOpen, flags & 1 == 0 || order != page + 1 { data.removeSubrange(from...); isOpen = false }
            var isLost = !isOpen && flags & 1 != 0, last: Int?
            page = order
            for k in 0..<n {
                let s = byte(segments + k), end = min(at + s, d.byteCount)
                if !isLost { for j in at..<end { data.append(d.load(fromByteOffset: j, as: UInt8.self)) } }
                at = end
                isOpen = s == 255
                if isOpen { continue }
                if !isLost { packets.append(from..<data.count); last = packets.count - 1 }
                isLost = false; from = data.count
            }
            if isLost { isOpen = false }
            if let last, time >= 0 { times.append((last, time)) }
        }
    }
    private static func isSound(_ d: RawSpan, _ i: Int) -> Bool {
        guard i + 8 <= d.byteCount else { return false }
        let v = d.load(fromByteOffset: i, as: UInt64.self, .bigEndian)
        return v >> 8 == 0x0176_6F72_6269_73 || v == 0x4F70_7573_4865_6164 || v >> 24 == 0x7F46_4C41_43
    }
}
