// Sound/FLAC.swift
// Sound that is made smaller without losing anything.

import MediaBits
import SIMDKit

struct FLACSettings: Sendable, Equatable {
    let rate: Int, channels: Int, bits: Int
    /// From where the head of a stream has them.
    init(_ b: Bits) { var b = b; rate = b.take(20); channels = b.take(3) + 1; bits = b.take(5) + 1 }
}

/// Where the frames of a file are.
struct FLACFrames: Sendable {
    var packets = Packets(size: 0), settings: FLACSettings, count = 0

    /// Nothing if it is another kind of file.
    init?(_ d: RawSpan) throws(MediaError) {
        // Titles that other programs have put before it.
        var i = 0
        if d.byteCount > 10, d.load(fromByteOffset: 0, as: UInt32.self, .bigEndian) >> 8 == 0x494433 {
            let n = d.load(fromByteOffset: 6, as: UInt32.self, .bigEndian)
            i = 10 + Int(n & 0x7F | n >> 1 & 0x3F80 | n >> 2 & 0x1F_C000 | n >> 3 & 0xFE0_0000)
        }
        guard i + 42 <= d.byteCount, d.load(fromByteOffset: i, as: UInt32.self, .bigEndian) == 0x664C_6143 else { return nil }
        var b = Bits(d, at: (i + 4) * 8 + 8)
        guard b.take(24) >= 34 else { throw .damaged }
        b.skip(16)
        packets.size = b.take(16)
        b.skip(48)
        settings = FLACSettings(b)
        b.skip(28)
        count = b.take(4) << 32 | b.take(32)
        guard packets.size >= 16, settings.rate > 0, settings.bits >= 4 else { throw .damaged }
        i += 4
        while i + 4 <= d.byteCount {
            let h = d.load(fromByteOffset: i, as: UInt32.self, .bigEndian)
            i += 4 + Int(h & 0xFF_FFFF)
            if h >> 31 == 1 { break }
        }
        // Each frame says which one it is, so that nothing else can be mistaken for the next.
        var at = 0, number = 0
        while i + 6 <= d.byteCount {
            if let f = FLACHeader(d, at: i, settings), f.number == (f.isVariable ? at : number) || packets.starts.isEmpty, f.size <= packets.size {
                if let last = packets.starts.last { packets.ends.append(i); if i <= last { throw .damaged } }
                packets.starts.append(i); packets.firsts.append(at)
                at += f.size; number += 1
                i += 6
            } else { i += 1 }
            // The next byte that has only ones.
            while i + 16 <= d.byteCount, d.load(fromByteOffset: i, as: SIMD16<UInt8>.self).max() != 255 { i += 16 }
            while i < d.byteCount, d.load(fromByteOffset: i, as: UInt8.self) != 255 { i += 1 }
        }
        if packets.starts.isEmpty { throw .short }
        packets.ends.append(d.byteCount); packets.firsts.append(at)
        if count == 0 || count > at { count = at }
    }
}

/// What a frame begins with.
struct FLACHeader {
    var size = 0, bits = 0, joint = 0, number = 0, isVariable = false, length = 0

    init?(_ d: RawSpan, at i: Int, _ s: FLACSettings) {
        guard i + 6 <= d.byteCount, d.load(fromByteOffset: i, as: UInt16.self, .bigEndian) & 0xFFFE == 0xFFF8 else { return nil }
        var b = Bits(d, at: i * 8 + 15)
        isVariable = b.flag()
        let kind = b.take(4), rate = b.take(4)
        joint = b.take(4)
        let depth = b.take(3)
        guard kind > 0, rate < 15, joint < 11, depth != 3, b.take(1) == 0, joint > 7 ? s.channels == 2 : joint + 1 == s.channels else { return nil }
        bits = depth == 0 ? s.bits : [0, 8, 12, 0, 16, 20, 24, 32][depth]
        // A number as text has it, but with up to 36 bits.
        let first = b.take(8), ones = (~UInt8(first)).leadingZeroBitCount
        guard ones != 1, ones < 8 else { return nil }
        number = ones == 0 ? first : first & (0x7F >> ones)
        for _ in 1..<max(ones, 1) { let c = b.take(8); if c >> 6 != 2 { return nil }; number = number << 6 | c & 63 }
        size = switch kind { case 1: 192; case 2...5: 576 << (kind - 2); case 6: b.take(8) + 1; case 7: b.take(16) + 1; default: 256 << (kind - 8) }
        if rate > 11 { b.skip(rate == 12 ? 8 : 16) }
        length = b.position / 8 - i
        guard i + length < d.byteCount else { return nil }
        var sum: UInt8 = 0
        for k in i..<i + length { sum ^= d.load(fromByteOffset: k, as: UInt8.self); for _ in 0..<8 { sum = sum << 1 ^ (sum & 128 != 0 ? 7 : 0) } }
        if sum != d.load(fromByteOffset: i + length, as: UInt8.self) { return nil }
        length += 1
    }
}

struct FLACDecoder: ~Copyable {
    let settings: FLACSettings
    /// The samples of each channel.
    private var channels: [[Int32]], turns = InlineArray<32, Int32>(repeating: 0)

    init(_ s: FLACSettings) { settings = s; channels = [[Int32]](repeating: [], count: s.channels) }

    mutating func decode(_ d: RawSpan, count: Int, into out: inout MutableSpan<Float>, at start: Int) -> Bool {
        guard let h = FLACHeader(d, at: 0, settings), h.size == count, h.bits <= 32 else { return false }
        var b = Bits(d, at: h.length * 8)
        for c in 0..<settings.channels {
            if channels[c].count != count { channels[c] = [Int32](repeating: 0, count: count) }
            // The difference of two channels has a bit more. Of 33 bits the lowest one is lost.
            let bits = h.bits + (h.joint == 8 && c == 1 || h.joint == 9 && c == 0 || h.joint == 10 && c == 1 ? 1 : 0)
            if bits > 32 { return false }
            if !Self.part(&b, bits, &channels[c], &turns) { return false }
        }
        if b.isShort { return false }
        let scale = 1 / Float(1 << UInt64(h.bits - 1))
        if settings.channels == 2 { let l = channels[0], r = channels[1]; Self.pair(l.span, r.span, h.joint, scale, &out, start) }
        else if settings.channels == 1 { let all = channels[0], x = all.span; for i in 0..<count { out[start &+ i] = Float(x[i]) * scale } }
        else { for c in channels.indices { let all = channels[c], x = all.span; for i in 0..<count { out[start &+ i &* channels.count &+ c] = Float(x[i]) * scale } } }
        return true
    }
    private static func pair(_ a: borrowing Span<Int32>, _ b: borrowing Span<Int32>, _ joint: Int, _ scale: Float, _ out: inout MutableSpan<Float>, _ start: Int) {
        typealias I = SIMD8<Int32>
        var out = out.mutableBytes, i = 0
        let n = a.count, a = a.bytes, b = b.bytes
        @inline(__always) func both(_ x: I, _ y: I) -> (I, I) {
            switch joint {
            case 8: return (x, x &- y)
            case 9: return (x &+ y, y)
            case 10: let l = x &+ ((y & 1) &+ y) &>> 1; return (l, l &- y)
            default: return (x, y)
            }
        }
        while i &+ 8 <= n {
            let (l, r) = both(a.load(fromByteOffset: i &* 4, as: I.self), b.load(fromByteOffset: i &* 4, as: I.self))
            let x = SIMD8<Float>(l) * scale, y = SIMD8<Float>(r) * scale
            out.storeBytes(of: SIMD8(x[0], y[0], x[1], y[1], x[2], y[2], x[3], y[3]), toByteOffset: (start &+ i &* 2) &* 4, as: SIMD8<Float>.self)
            out.storeBytes(of: SIMD8(x[4], y[4], x[5], y[5], x[6], y[6], x[7], y[7]), toByteOffset: (start &+ i &* 2 &+ 8) &* 4, as: SIMD8<Float>.self)
            i &+= 8
        }
        while i < n {
            let (l, r) = both(I(repeating: a.load(fromByteOffset: i &* 4, as: Int32.self)), I(repeating: b.load(fromByteOffset: i &* 4, as: Int32.self)))
            out.storeBytes(of: Float(l[0]) * scale, toByteOffset: (start &+ i &* 2) &* 4, as: Float.self)
            out.storeBytes(of: Float(r[0]) * scale, toByteOffset: (start &+ i &* 2 &+ 1) &* 4, as: Float.self)
            i &+= 1
        }
    }

    /// Reads one channel.
    private static func part(_ b: inout Bits, _ depth: Int, _ all: inout [Int32], _ turns: inout InlineArray<32, Int32>) -> Bool {
        var x = all.mutableSpan
        let n = x.count
        if b.flag() { return false }
        let kind = b.take(6), wasted = b.flag() ? b.zeros() + 1 : 0, bits = depth - wasted
        guard bits > 0 else { return false }
        switch kind {
        case 0: let v = Int32(truncatingIfNeeded: b.signed(bits)); for i in 0..<n { x[i] = v }
        case 1: for i in 0..<n { x[i] = Int32(truncatingIfNeeded: b.signed(bits)) }
        case 8...12:
            let order = kind - 8
            guard order <= n else { return false }
            for i in 0..<order { x[i] = Int32(truncatingIfNeeded: b.signed(bits)) }
            guard rest(&b, &x, order) else { return false }
            fixed(&x, order)
        case 32...63:
            let order = kind - 31
            guard order <= n else { return false }
            for i in 0..<order { x[i] = Int32(truncatingIfNeeded: b.signed(bits)) }
            let precision = b.take(4) + 1, shift = b.signed(5)
            guard precision < 16, shift >= 0 else { return false }
            for i in 0..<order { turns[i] = Int32(truncatingIfNeeded: b.signed(precision)) }
            guard rest(&b, &x, order) else { return false }
            if bits + precision + (Int.bitWidth - (order - 1).leadingZeroBitCount) <= 32 { predict(&x, &turns, order, Int32(shift)) } else { predictLong(&x, &turns, order, Int64(shift)) }
        default: return false
        }
        if wasted > 0 { for i in 0..<n { x[i] = x[i] &<< Int32(wasted) } }
        return true
    }
    /// The numbers that say how far a guess was off. Small ones are short: ones for how large they are, then the lowest bits.
    private static func rest(_ b: inout Bits, _ x: inout MutableSpan<Int32>, _ order: Int) -> Bool {
        let kind = b.take(2), order2 = b.take(4), size = x.count >> order2
        guard kind < 2, size << order2 == x.count, size >= order else { return false }
        var i = order
        for p in 1...1 << order2 {
            let k = b.take(4 + kind), end = p * size
            if k == (kind == 0 ? 15 : 31) {
                let n = b.take(5)
                while i < end { x[i] = Int32(truncatingIfNeeded: b.signed(n)); i &+= 1 }
                continue
            }
            if b.isShort || !numbers(&b, &x, i, end, UInt64(k)) { return false }
            i = end
        }
        return true
    }
    @inline(never) private static func numbers(_ b: inout Bits, _ x: inout MutableSpan<Int32>, _ from: Int, _ end: Int, _ k: UInt64) -> Bool {
        var i = from
        while i < end {
            var a = b.ahead, used = 0
            // As many as surely fit in what is ahead.
            while i < end {
                let q = a.leadingZeroBitCount, n = q &+ 1 &+ Int(k)
                if used &+ n > 57 { break }
                let v = UInt32(truncatingIfNeeded: q) &<< UInt32(k) | UInt32(truncatingIfNeeded: (((a &<< UInt64(q)) &<< 1) &>> 1) &>> (63 &- k))
                x[i] = Int32(bitPattern: v &>> 1 ^ (0 &- (v & 1)))
                a = a &<< UInt64(n); used &+= n; i &+= 1
            }
            b.skip(used)
            if used == 0 {
                let q = b.zeros(), low = k == 0 ? 0 : b.take(Int(k)), v = UInt32(truncatingIfNeeded: q << Int(k) | low)
                if b.isShort { return false }
                x[i] = Int32(bitPattern: v &>> 1 ^ (0 &- (v & 1))); i &+= 1
            }
        }
        return true
    }
    private static func fixed(_ x: inout MutableSpan<Int32>, _ order: Int) {
        let n = x.count
        guard order > 0, n > order else { return }
        // Sums of sums, kept instead of read again.
        var a = x[order - 1], b: Int32 = 0, c: Int32 = 0, d: Int32 = 0
        if order > 1 { b = a &- x[order - 2] }
        if order > 2 { c = b &- (x[order - 2] &- x[order - 3]) }
        if order > 3 { d = c &- (x[order - 2] &- 2 &* x[order - 3] &+ x[order - 4]) }
        switch order {
        case 1: for i in order..<n { a = a &+ x[i]; x[i] = a }
        case 2: for i in order..<n { b = b &+ x[i]; a = a &+ b; x[i] = a }
        case 3: for i in order..<n { c = c &+ x[i]; b = b &+ c; a = a &+ b; x[i] = a }
        default: for i in order..<n { d = d &+ x[i]; c = c &+ d; b = b &+ c; a = a &+ b; x[i] = a }
        }
    }
    private static func predict(_ x: inout MutableSpan<Int32>, _ t: inout InlineArray<32, Int32>, _ order: Int, _ shift: Int32) {
        for i in order..<x.count {
            var s: Int32 = 0
            for k in 0..<order { s = s &+ t[k & 31] &* x[i &- 1 &- k] }
            x[i] = x[i] &+ s &>> shift
        }
    }
    private static func predictLong(_ x: inout MutableSpan<Int32>, _ t: inout InlineArray<32, Int32>, _ order: Int, _ shift: Int64) {
        for i in order..<x.count {
            var s: Int64 = 0
            for k in 0..<order { s = s &+ Int64(t[k & 31]) &* Int64(x[i &- 1 &- k]) }
            x[i] = x[i] &+ Int32(truncatingIfNeeded: s &>> shift)
        }
    }
}
