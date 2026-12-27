// Sound/ADTS.swift
// AAC on its own, where each frame says what it is.

import MediaBits

struct ADTSFrames: Sendable {
    var packets = Packets(size: 1024), settings: AACSettings

    init(_ d: RawSpan) throws(MediaError) {
        var i = 0, first: AACSettings?
        if d.byteCount > 10, d.load(fromByteOffset: 0, as: UInt16.self, .bigEndian) == 0x4944 {
            let n = d.load(fromByteOffset: 6, as: UInt32.self, .bigEndian)
            i = 10 &+ Int(n & 0x7F | n &>> 1 & 0x3F80 | n &>> 2 & 0x1F_C000 | n &>> 3 & 0xFE0_0000)
        }
        while i + 7 <= d.byteCount {
            var start = 0, length = 0, after = 0, more = 0
            guard let s = AACSettings(frame: d, at: i, &start, &length), first == nil || s == first, i + length <= d.byteCount,
                  first != nil || i + length == d.byteCount || AACSettings(frame: d, at: i + length, &after, &more) != nil else { i += 1; continue }
            first = s
            packets.starts.append(i + start); packets.ends.append(i + length)
            i += length
        }
        guard let first else { throw .unsupported }
        settings = first
    }
}
