// Sound/ALAC.swift
// Apple's sound that is made smaller without losing anything.

import MediaBits

struct ALACSettings: Sendable, Equatable {
    var size = 4096, bits = 16, history = 40, start = 10, limit = 14, channels = 2, rate = 44100

    init(_ d: RawSpan) throws(MediaError) {
        var i = 0
        // Old files have it in boxes.
        while d.byteCount - i >= 8, d.load(fromByteOffset: i + 4, as: UInt32.self, .bigEndian) == 0x6672_6D61 || d.load(fromByteOffset: i + 4, as: UInt32.self, .bigEndian) == 0x616C_6163 { i += 12 }
        // Without these, it is in a box that has 4 bytes for its version.
        if i == 0, d.byteCount >= 28 { i = 4 }
        guard d.byteCount >= i + 24 else { throw .short }
        var b = Bits(d, at: i * 8)
        size = b.take(32); b.skip(8); bits = b.take(8); history = b.take(8); start = b.take(8); limit = b.take(8); channels = b.take(8)
        b.skip(80); rate = b.take(32)
        guard 1...16384 ~= size, [16, 20, 24, 32].contains(bits), 1...8 ~= channels, rate > 0, limit <= 16 else { throw .unsupported }
    }
}

struct ALACDecoder: ~Copyable {
    let settings: ALACSettings
    private var a: [Int32], b: [Int32]

    init(_ s: ALACSettings) { settings = s; a = [Int32](repeating: 0, count: s.size); b = a }

    mutating func decode(_ d: RawSpan, count: Int, into out: inout MutableSpan<Float>, at start: Int) -> Bool {
        var bits = Bits(d), next = 0
        let channels = settings.channels
        // The centre comes first in the file, but third for players.
        let order: InlineArray<8, Int> = switch channels { case 3, 4, 5: [2, 0, 1, 3, 4, 5, 6, 7]; case 6: [2, 0, 1, 4, 5, 3, 6, 7]; case 7: [2, 0, 1, 4, 5, 6, 3, 7]; case 8: [2, 6, 7, 0, 1, 4, 5, 3]; default: [0, 1, 2, 3, 4, 5, 6, 7] }
        while true {
            let kind = bits.take(3)
            if bits.isShort { return false }
            switch kind {
            case 0, 1, 3:
                let n = kind == 1 ? 2 : 1
                guard next + n <= channels, element(&bits, n, count, &out, start, order[next], order[min(next + 1, 7)]) else { return false }
                next += n
            case 4:
                bits.skip(4)
                let isAligned = bits.flag()
                var n = bits.take(8)
                if n == 255 { n += bits.take(8) }
                if isAligned { bits.align() }
                bits.skip(n * 8)
            case 6: var n = bits.take(4); if n == 15 { n += bits.take(8) - 1 }; bits.skip(n * 8)
            case 7: return next == channels
            default: return false
            }
        }
    }
    private mutating func element(_ bits: inout Bits, _ n: Int, _ count: Int, _ out: inout MutableSpan<Float>, _ start: Int, _ first: Int, _ second: Int) -> Bool {
        bits.skip(16)
        let isPartial = bits.flag(), low = bits.take(2) * 8, isPlain = bits.flag()
        let size = isPartial ? bits.take(32) : settings.size, scale = 1 / Float(1 << UInt64(settings.bits - 1)), all = settings.channels
        guard size <= settings.size, low < settings.bits else { return false }
        if isPlain {
            for i in 0..<size { a[i] = Int32(truncatingIfNeeded: bits.signed(settings.bits)); if n == 2 { b[i] = Int32(truncatingIfNeeded: bits.signed(settings.bits)) } }
            for i in 0..<min(size, count) { out[start + i * all + first] = Float(a[i]) * scale; if n == 2 { out[start + i * all + second] = Float(b[i]) * scale } }
            return !bits.isShort
        }
        let mixBits = Int32(bits.take(8)), mix = Int32(bits.signed(8)), depth = settings.bits - low + n - 1
        guard mixBits < 32, depth <= 32 else { return false }
        var turns = InlineArray<2, InlineArray<32, Int32>>(repeating: .init(repeating: 0)), heads = InlineArray<2, (mode: Int, shift: Int, history: Int, order: Int)>(repeating: (0, 0, 0, 0))
        for c in 0..<n {
            heads[c] = (bits.take(4), bits.take(4), bits.take(3), bits.take(5))
            for i in 0..<heads[c].order { turns[c][i] = Int32(bits.signed(16)) }
        }
        var lowest = bits
        bits.skip(low * size * n)
        for c in 0..<n {
            let h = heads[c]
            guard c == 0 ? Self.numbers(&bits, &a, size, settings, h.history, depth) : Self.numbers(&bits, &b, size, settings, h.history, depth) else { return false }
        }
        if n == 2 { Self.predict(&a, &b, size, &turns, heads, depth) } else { Self.predict(&a, size, &turns[0], heads[0].mode, heads[0].order, heads[0].shift, depth) }
        let l = a.span, r = b.span
        for i in 0..<min(size, count) {
            var x = l[i], y = r[i]
            if n == 2, mix != 0 { let d = y; x = x &+ d &- (mix &* d) &>> mixBits; y = x &- d }
            if low > 0 {
                x = x &<< Int32(low) | Int32(truncatingIfNeeded: lowest.take(low))
                if n == 2 { y = y &<< Int32(low) | Int32(truncatingIfNeeded: lowest.take(low)) }
            }
            out[start &+ i &* all &+ first] = Float(x) * scale
            if n == 2 { out[start &+ i &* all &+ second] = Float(y) * scale }
        }
        return !bits.isShort
    }
    /// Numbers of which small ones are short. How long they are follows from those before.
    private static func numbers(_ place: inout Bits, _ all: inout [Int32], _ n: Int, _ s: ALACSettings, _ factor: Int, _ depth: Int) -> Bool {
        var bits = Bits(place.bytes, at: place.position)
        defer { place.position = bits.position }
        var x = all.mutableSpan, mean = s.start, i = 0, isOdd = 0
        let history = s.history * factor / 4
        @inline(__always) func next(_ bits: inout Bits, _ k: Int, _ long: Int) -> Int {
            let a = bits.ahead, ones = (~a).leadingZeroBitCount
            if ones >= 9 { bits.skip(9); return bits.take(long) }
            let v = Int(truncatingIfNeeded: ((a &<< UInt64(ones &+ 1)) &>> 1) &>> UInt64(63 &- k)), isSmall = v < 2 ? 1 : 0
            bits.skip(ones &+ 1 &+ k &- isSmall)
            return ones &* (1 &<< k &- 1) &+ v &- 1 &+ isSmall &* (1 &- v)
        }
        while i < n {
            if bits.isShort { return false }
            let k = min(63 &- (mean &>> 9 &+ 3).leadingZeroBitCount, s.limit), v = next(&bits, k, depth) &+ isOdd
            x[i] = Int32(truncatingIfNeeded: v & 1 == 1 ? 0 &- (v &+ 1) &>> 1 : v &>> 1)
            i &+= 1
            mean = v &- isOdd > 0xFFFF ? 0xFFFF : history &* v &+ mean &- (history &* mean) &>> 9
            isOdd = 0
            if mean < 128, i < n {
                // Then there may be many zeros.
                let k = (UInt32(truncatingIfNeeded: mean).leadingZeroBitCount) &- 24 &+ (mean &+ 16) &>> 6, zeros = next(&bits, k, 16)
                guard zeros <= n &- i else { return false }
                for _ in 0..<zeros { x[i] = 0; i &+= 1 }
                isOdd = zeros < 65535 ? 1 : 0
                mean = 0
            }
        }
        return true
    }
    /// Adds a guess from the samples before, which gets better on the way.
    private static func predict(_ all: inout [Int32], _ n: Int, _ t: inout InlineArray<32, Int32>, _ mode: Int, _ order: Int, _ shift: Int, _ depth: Int) {
        var x = all.mutableSpan
        let cut = Int32(32 - depth), half: Int32 = shift > 0 ? 1 << Int32(shift - 1) : 0, shift = Int32(shift)
        @inline(__always) func fit(_ v: Int32) -> Int32 { (v &<< cut) &>> cut }
        if mode != 0 || order == 31 { for i in 1..<max(n, 1) { x[i] = fit(x[i] &+ x[i &- 1]) } }
        if order == 31 || order == 0 { return }
        for i in 1..<min(order + 1, max(n, 1)) { x[i] = fit(x[i] &+ x[i &- 1]) }
        if order <= 8, n > order + 1 {
            var p = Predictor(x, t, order, shift, cut)
            for i in order + 1..<n { p.next(&x, i) }
            return
        }
        var i = order + 1
        while i < n {
            let top = x[i &- order &- 1], error = x[i]
            var sum: Int32 = 0
            for k in 0..<order { sum = sum &+ t[k & 31] &* (x[i &- 1 &- k] &- top) }
            x[i] = fit(error &+ top &+ (sum &+ half) &>> shift)
            if error != 0 {
                var left = error, k = order &- 1
                let sign: Int32 = error > 0 ? 1 : -1
                while k >= 0, sign > 0 ? left > 0 : left < 0 {
                    let d = top &- x[i &- 1 &- k], s = d.signum() &* sign
                    t[k & 31] = t[k & 31] &- s
                    left = left &- Int32(truncatingIfNeeded: order &- k) &* ((s &* d) &>> shift)
                    k &-= 1
                }
            }
            i &+= 1
        }
    }
    /// Both channels at the same time, for which a processor has the room.
    private static func predict(
        _ a: inout [Int32], _ b: inout [Int32], _ n: Int, _ t: inout InlineArray<2, InlineArray<32, Int32>>, _ heads: InlineArray<2, (mode: Int, shift: Int, history: Int, order: Int)>, _ depth: Int
    ) {
        let f = heads[0], g = heads[1], first = max(f.order, g.order) + 1
        guard f.mode == 0, g.mode == 0, 1...8 ~= f.order, 1...8 ~= g.order, n > first else {
            predict(&a, n, &t[0], f.mode, f.order, f.shift, depth); predict(&b, n, &t[1], g.mode, g.order, g.shift, depth)
            return
        }
        // The first few on their own, until both have enough before them.
        predict(&a, f.order + 1, &t[0], 0, f.order, f.shift, depth); predict(&b, g.order + 1, &t[1], 0, g.order, g.shift, depth)
        var x = a.mutableSpan, y = b.mutableSpan
        let cut = Int32(32 - depth)
        var p = Predictor(x, t[0], f.order, Int32(f.shift), cut), q = Predictor(y, t[1], g.order, Int32(g.shift), cut)
        for i in f.order + 1..<first { p.next(&x, i) }
        for i in g.order + 1..<first { q.next(&y, i) }
        for i in first..<n { p.next(&x, i); q.next(&y, i) }
    }
}

/// Guesses a sample from up to eight before it, all at once and without asking anything.
private struct Predictor {
    typealias I = SIMD8<Int32>
    var past = I.zero, turns = I.zero, weights = I.zero, there = I.zero
    let order: Int, shift: Int32, cut: Int32, most: Int32, half: Int32

    init(_ x: borrowing MutableSpan<Int32>, _ t: InlineArray<32, Int32>, _ order: Int, _ shift: Int32, _ cut: Int32) {
        for k in 0..<order { past[k] = x[order - k]; turns[k] = t[k]; weights[k] = Int32(order - k); there[k] = -1 }
        self.order = order; self.shift = shift; self.cut = cut; most = (1 &<< shift) &- 1; half = shift > 0 ? 1 << (shift - 1) : 0
    }
    @inline(__always) mutating func next(_ x: inout MutableSpan<Int32>, _ i: Int) {
        let top = x[i &- order &- 1], error = x[i], d = past &- top, products = turns &* d
        let four = products.lowHalf &+ products.highHalf, two = four.lowHalf &+ four.highHalf
        var v = error &+ top &+ (two[0] &+ two[1] &+ half) &>> shift
        v = (v &<< cut) &>> cut
        x[i] = v
        // Each factor goes one up or down, from the last on, until what they change makes up for the error.
        let sign = error &>> 31, isLess = d &>> 31, size = (d ^ isLess) &- isLess, step = ((I(repeating: 0) &- d) &>> 31) &- isLess
        let part = weights &* ((size &+ (sign & most)) &>> shift)
        var sums = part &+ I(part[1], part[2], part[3], part[4], part[5], part[6], part[7], 0)
        sums = sums &+ I(sums[2], sums[3], sums[4], sums[5], sums[6], sums[7], 0, 0)
        sums = sums &+ I(sums[4], sums[5], sums[6], sums[7], 0, 0, 0, 0)
        let isWanted = (sums &- part &- ((error ^ sign) &- sign)) &>> 31 & there
        turns = turns &- (((step ^ sign) &- sign) & isWanted)
        past = I(v, past[0], past[1], past[2], past[3], past[4], past[5], past[6])
    }
}
