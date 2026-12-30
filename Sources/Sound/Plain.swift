// Sound/Plain.swift
// Sound that is written down as it is, in the files of Windows, Apple and NeXT.

import MediaBits
import Movies

/// How a number for a sample is written.
struct PlainFormat: Sendable, Equatable {
    enum Kind: Sendable { case unsigned, signed, float, aLaw, muLaw }
    var kind: Kind, bytes: Int, isBig = false

    func decode(_ d: RawSpan, into out: inout MutableSpan<Float>, at start: Int) {
        let n = min(d.byteCount / bytes, out.count - start)
        switch (kind, bytes) {
        case (.signed, 2):
            // Eight at a time.
            var out = out.mutableBytes, i = 0
            while i &+ 8 <= n {
                let v = d.load(fromByteOffset: i &* 2, as: SIMD8<Int16>.self), w = isBig ? SIMD8<Int16>(truncatingIfNeeded: v &<< 8 | (v &>> 8 & 255)) : v
                out.storeBytes(of: SIMD8<Float>(w) / 32768, toByteOffset: (start &+ i) &* 4, as: SIMD8<Float>.self)
                i &+= 8
            }
            while i < n { out.storeBytes(of: Float(Int16(bitPattern: d.load(fromByteOffset: i * 2, as: UInt16.self, isBig ? .bigEndian : .littleEndian))) / 32768, toByteOffset: (start + i) * 4, as: Float.self); i += 1 }
        case (.unsigned, _): for i in 0..<n { out[start &+ i] = (Float(d.load(fromByteOffset: i, as: UInt8.self)) - 128) / 128 }
        case (.signed, 1): for i in 0..<n { out[start &+ i] = Float(d.load(fromByteOffset: i, as: Int8.self)) / 128 }
        case (.signed, 3):
            for i in 0..<n {
                let a = UInt32(d.load(fromByteOffset: i &* 3, as: UInt8.self)), b = UInt32(d.load(fromByteOffset: i &* 3 &+ 1, as: UInt8.self)), c = UInt32(d.load(fromByteOffset: i &* 3 &+ 2, as: UInt8.self))
                out[start &+ i] = Float(Int32(bitPattern: (isBig ? a &<< 24 | b &<< 16 | c &<< 8 : c &<< 24 | b &<< 16 | a &<< 8))) / 2147483648
            }
        case (.signed, _): for i in 0..<n { out[start &+ i] = Float(Int32(bitPattern: d.load(fromByteOffset: i &* 4, as: UInt32.self, isBig ? .bigEndian : .littleEndian))) / 2147483648 }
        case (.float, 4): for i in 0..<n { out[start &+ i] = Float(bitPattern: d.load(fromByteOffset: i &* 4, as: UInt32.self, isBig ? .bigEndian : .littleEndian)) }
        case (.float, _): for i in 0..<n { out[start &+ i] = Float(Double(bitPattern: d.load(fromByteOffset: i &* 8, as: UInt64.self, isBig ? .bigEndian : .littleEndian))) }
        case (.aLaw, _), (.muLaw, _): for i in 0..<n { out[start &+ i] = kind == .aLaw ? Self.aLaw(d.load(fromByteOffset: i, as: UInt8.self)) : Self.muLaw(d.load(fromByteOffset: i, as: UInt8.self)) }
        }
    }
    /// What telephones use: small numbers are more exact than large ones.
    static func muLaw(_ v: UInt8) -> Float {
        let u = ~v, n = Int32(u & 15) << 3 + 132, x = n << Int32(u >> 4 & 7) - 132
        return Float(u & 128 != 0 ? -x : x) / 32768
    }
    static func aLaw(_ v: UInt8) -> Float {
        let u = v ^ 0x55, e = Int32(u >> 4 & 7), n = Int32(u & 15) << 4 + 8, x = e == 0 ? n : (n + 256) << (e - 1)
        return Float(u & 128 != 0 ? x : -x) / 32768
    }
}

/// Where the samples of such a file are, and how they are written.
struct PlainFile {
    var format = PlainFormat(kind: .signed, bytes: 2), channels = 0, rate = 0, start = 0, end = 0

    /// Cuts the samples into packets.
    var packets: Packets {
        var p = Packets(size: 4096)
        let n = channels * format.bytes, all = (end - start) / n
        for i in stride(from: 0, to: all, by: p.size) { p.starts.append(start + i * n); p.ends.append(start + min(i + p.size, all) * n); p.firsts.append(i) }
        p.firsts.append(all)
        return p
    }
    init(_ rate: Int, _ channels: Int, _ start: Int, _ end: Int) { self.rate = rate; self.channels = channels; self.start = start; self.end = end }
    /// Nothing if it is another kind of file.
    init?(_ w: inout MediaWindow) throws(MediaError) {
        guard w.source.count >= 12 else { return nil }
        switch w.word(at: 0) {
        case 0x5249_4646, 0x5246_3634: guard w.word(at: 8) == 0x5741_5645 else { return nil }; try readWAV(&w)
        case 0x464F_524D: guard w.word(at: 8) & 0xFFFF_FF00 == 0x4149_4600 else { return nil }; try readAIFF(&w)
        case 0x2E73_6E64: try readAU(&w)
        default: return nil
        }
        guard rate > 0, 1...64 ~= channels, format.bytes > 0 else { throw .damaged }
        end = min(end, w.source.count)
        if start > end { throw .damaged }
    }
    private mutating func readWAV(_ w: inout MediaWindow) throws(MediaError) {
        var i = 12, long: Int?
        while i + 8 <= w.source.count {
            // The head of a chunk, and of what is in it all that can be of use. There, `at` is where that begins.
            let (part, r) = w.take(i..<i + 64), d = part.span.bytes.extracting(r), at = 8
            guard d.byteCount >= at else { break }
            let name = d.load(fromByteOffset: 0, as: UInt32.self, .bigEndian), n = Int(d.load(fromByteOffset: 4, as: UInt32.self, .littleEndian))
            if name == 0x6473_3634, at + 16 <= d.byteCount { long = Int(truncatingIfNeeded: d.load(fromByteOffset: at + 8, as: UInt64.self, .littleEndian)) }
            if name == 0x666D_7420, n >= 16, at + min(n, 40) <= d.byteCount {
                var kind = Int(d.load(fromByteOffset: at, as: UInt16.self, .littleEndian))
                channels = Int(d.load(fromByteOffset: at + 2, as: UInt16.self, .littleEndian)); rate = Int(d.load(fromByteOffset: at + 4, as: UInt32.self, .littleEndian))
                if kind == 0xFFFE, n >= 26 { kind = Int(d.load(fromByteOffset: at + 24, as: UInt16.self, .littleEndian)) }
                let bytes = Int(d.load(fromByteOffset: at + 12, as: UInt16.self, .littleEndian)) / max(channels, 1)
                switch (kind, bytes) {
                case (1, 1): format = PlainFormat(kind: .unsigned, bytes: 1)
                case (1, 2...4): format = PlainFormat(kind: .signed, bytes: bytes)
                case (3, 4), (3, 8): format = PlainFormat(kind: .float, bytes: bytes)
                case (6, 1): format = PlainFormat(kind: .aLaw, bytes: 1)
                case (7, 1): format = PlainFormat(kind: .muLaw, bytes: 1)
                default: throw .unsupported
                }
            }
            if name == 0x6461_7461 {
                // A file that was cut off, or never closed, goes on until its end.
                start = i + at; end = n == 0xFFFF_FFFF ? long.map { $0 < w.source.count ? start + $0 : w.source.count } ?? w.source.count : start + n
                return
            }
            i += at + n + n & 1
        }
        throw .short
    }
    private mutating func readAIFF(_ w: inout MediaWindow) throws(MediaError) {
        var i = 12
        while i + 8 <= w.source.count {
            // The head of a chunk, and of what is in it all that can be of use. There, `at` is where that begins.
            let (part, r) = w.take(i..<i + 64), d = part.span.bytes.extracting(r), at = 8
            guard d.byteCount >= at else { break }
            let name = d.load(fromByteOffset: 0, as: UInt32.self, .bigEndian), n = Int(d.load(fromByteOffset: 4, as: UInt32.self, .bigEndian))
            if name == 0x434F_4D4D, n >= 18, at + min(n, 22) <= d.byteCount {
                channels = Int(d.load(fromByteOffset: at, as: UInt16.self, .bigEndian))
                let bytes = (Int(d.load(fromByteOffset: at + 6, as: UInt16.self, .bigEndian)) + 7) / 8
                // A number with 80 bits.
                let e = Int(d.load(fromByteOffset: at + 8, as: UInt16.self, .bigEndian)) - 16383, m = d.load(fromByteOffset: at + 10, as: UInt64.self, .bigEndian)
                rate = 0...62 ~= e ? Int(m >> UInt64(63 - e)) : 0
                let kind = n >= 22 ? d.load(fromByteOffset: at + 18, as: UInt32.self, .bigEndian) : 0x4E4F_4E45
                switch kind {
                case 0x4E4F_4E45, 0x7477_6F73: format = PlainFormat(kind: .signed, bytes: bytes, isBig: true)
                case 0x736F_7774: format = PlainFormat(kind: .signed, bytes: bytes)
                case 0x666C_3332, 0x464C_3332: format = PlainFormat(kind: .float, bytes: 4, isBig: true)
                case 0x666C_3634, 0x464C_3634: format = PlainFormat(kind: .float, bytes: 8, isBig: true)
                case 0x616C_6177, 0x414C_4157: format = PlainFormat(kind: .aLaw, bytes: 1)
                case 0x756C_6177, 0x554C_4157: format = PlainFormat(kind: .muLaw, bytes: 1)
                default: throw .unsupported
                }
                if !(1...8 ~= format.bytes) || format.kind == .signed && format.bytes > 4 { throw .damaged }
            }
            if name == 0x5353_4E44, at + 8 <= d.byteCount { start = i + at + 8 + Int(d.load(fromByteOffset: at, as: UInt32.self, .bigEndian)); end = i + at + n }
            i += at + n + n & 1
        }
        if end == 0 { throw .short }
    }
    private mutating func readAU(_ w: inout MediaWindow) throws(MediaError) {
        let (part, r) = w.take(0..<24), d = part.span.bytes.extracting(r)
        guard d.byteCount >= 24 else { throw .short }
        start = Int(d.load(fromByteOffset: 4, as: UInt32.self, .bigEndian))
        let n = d.load(fromByteOffset: 8, as: UInt32.self, .bigEndian), kind = d.load(fromByteOffset: 12, as: UInt32.self, .bigEndian)
        rate = Int(d.load(fromByteOffset: 16, as: UInt32.self, .bigEndian)); channels = Int(d.load(fromByteOffset: 20, as: UInt32.self, .bigEndian))
        end = n == .max ? w.source.count : start + Int(n)
        switch kind {
        case 1: format = PlainFormat(kind: .muLaw, bytes: 1)
        case 2...5: format = PlainFormat(kind: .signed, bytes: Int(kind) - 1, isBig: true)
        case 6, 7: format = PlainFormat(kind: .float, bytes: kind == 6 ? 4 : 8, isBig: true)
        case 27: format = PlainFormat(kind: .aLaw, bytes: 1)
        default: throw .unsupported
        }
    }
}

extension Samples {
    /// How exact a file is that isn't compressed.
    public enum Depth: Sendable { case int16, int24, float32 }

    /// A WAV file.
    public func wav(_ depth: Depth = .int16) -> [UInt8] {
        let bytes = depth == .int16 ? 2 : depth == .int24 ? 3 : 4, n = values.count * bytes
        var d: [UInt8] = []
        d.reserveCapacity(n + 46)
        func put(_ v: Int, _ n: Int) { for i in 0..<n { d.append(UInt8(truncatingIfNeeded: v >> (8 * i))) } }
        func name(_ v: Int) { for i in 0..<4 { d.append(UInt8(truncatingIfNeeded: v >> (24 - 8 * i))) } }
        name(0x5249_4646); put(min(36 + n + n & 1, 0xFFFF_FFFF), 4); name(0x5741_5645); name(0x666D_7420); put(16, 4)
        put(depth == .float32 ? 3 : 1, 2); put(channels, 2); put(rate, 4); put(rate * channels * bytes, 4); put(channels * bytes, 2); put(bytes * 8, 2)
        name(0x6461_7461); put(min(n, 0xFFFF_FFFF), 4)
        for v in values {
            switch depth {
            case .int16: put(Int((min(max(v, -1), 1) * 32768).rounded(.toNearestOrEven).clamped(to: -32768...32767)), 2)
            case .int24: put(Int((min(max(v, -1), 1) * 8388608).rounded(.toNearestOrEven).clamped(to: -8388608...8388607)), 3)
            case .float32: put(Int(v.bitPattern), 4)
            }
        }
        if n & 1 == 1 { d.append(0) }
        return d
    }
}
extension Float { func clamped(to r: ClosedRange<Float>) -> Float { min(max(self, r.lowerBound), r.upperBound) } }
