// Film/VP9Pixels.swift
// Pixels of VP9 films: from between those of other pictures, from around a block, what is added, and softer edges.

import SIMDKit

enum VP9Pixels {
    typealias S = SIMD8<Int16>
    typealias I = SIMD8<Int32>

    @inline(__always) static func load(_ d: borrowing RawSpan, _ i: Int) -> S { d.load(fromByteOffset: i &* 2, as: S.self) }
    @inline(__always) static func store(_ v: S, _ d: inout MutableRawSpan, _ i: Int) { d.storeBytes(of: v, toByteOffset: i &* 2, as: S.self) }
    /// Not less than 0 and not more than the largest number there is.
    @inline(__always) static func within(_ v: S, _ most: Int16) -> S { v.limited(0, most) }
    @inline(__always) static func within(_ v: I, _ most: Int32) -> S { S(low: v.limited(most)) }

    // MARK: - From other pictures

    /// Eight factors, of which those in the middle count most.
    typealias Taps = SIMD8<Int16>

    /// Eight sums of eight numbers times their factors.
    @inline(__always) private static func sum(_ t: Taps, _ v0: S, _ v1: S, _ v2: S, _ v3: S, _ v4: S, _ v5: S, _ v6: S, _ v7: S, _ bits: Int) -> S {
        if bits == 8 {
            // Without a sign, and with something added so that it is never below 0, all of it has just 16 bits.
            let a = v0 &* t[0] &+ v1 &* t[1] &+ v2 &* t[2] &+ v3 &* t[3], b = v4 &* t[4] &+ v5 &* t[5] &+ v6 &* t[6] &+ v7 &* t[7]
            return (((a &+ b &+ 16448) &>> 7) & 511 &- 128).limited
        }
        let a = I(v0) &* Int32(t[0]) &+ I(v1) &* Int32(t[1]) &+ I(v2) &* Int32(t[2]) &+ I(v3) &* Int32(t[3])
        let b = I(v4) &* Int32(t[4]) &+ I(v5) &* Int32(t[5]) &+ I(v6) &* Int32(t[6]) &+ I(v7) &* Int32(t[7])
        return within((a &+ b &+ 64) &>> 7, 1 &<< Int32(bits) &- 1)
    }
    /// Between the pixels of a row, for the first eight after three others.
    @inline(__always) private static func between(_ t: Taps, _ d: RawSpan, _ i: Int, _ bits: Int) -> S {
        let q = d.load(fromByteOffset: i &* 2, as: SIMD16<Int16>.self)
        return sum(t, q.eight(from: 0), q.eight(from: 1), q.eight(from: 2), q.eight(from: 3), q.eight(from: 4), q.eight(from: 5), q.eight(from: 6), q.eight(from: 7), bits)
    }

    /// Brings pixels from another picture, from between its pixels where there are factors for that.
    /// - Parameters:
    ///   - stride: How far apart rows are, here and there.
    ///   - isSecond: Whether what is there already is the other half of it.
    static func fetch(_ d: RawSpan, _ at: Int, _ across: Taps?, _ down: Taps?, _ w: Int, _ h: Int, _ bits: Int, isSecond: Bool, _ out: inout MutableRawSpan, _ to: Int, _ stride: Int) {
        // Everything is made once for each of these, so that nothing is asked inside.
        switch (bits == 8, isSecond) {
        case (true, false): fetch(d, at, across, down, w, h, 8, &out, to, stride) { v, out, i in store(v, &out, i) }
        case (true, true): fetch(d, at, across, down, w, h, 8, &out, to, stride) { v, out, i in store((v &+ load(out.bytes, i) &+ 1) &>> 1, &out, i) }
        case (false, false): fetch(d, at, across, down, w, h, bits, &out, to, stride) { v, out, i in store(v, &out, i) }
        case (false, true): fetch(d, at, across, down, w, h, bits, &out, to, stride) { v, out, i in store((v &+ load(out.bytes, i) &+ 1) &>> 1, &out, i) }
        }
    }
    @inline(__always) private static func fetch(_ d: RawSpan, _ at: Int, _ across: Taps?, _ down: Taps?, _ w: Int, _ h: Int, _ bits: Int, _ out: inout MutableRawSpan, _ to: Int, _ stride: Int, _ put: (S, inout MutableRawSpan, Int) -> Void) {
        let n = (w &+ 7) &>> 3
        /// Goes down eight columns. Each row is only taken once.
        @inline(__always) func fall(_ u: Taps, _ k: Int, _ out: inout MutableRawSpan, _ row: (Int) -> S) {
            var v0 = row(0), v1 = row(1), v2 = row(2), v3 = row(3), v4 = row(4), v5 = row(5), v6 = row(6), i = to &+ k &* 8
            for r in 0..<h {
                let v7 = row(r &+ 7)
                put(sum(u, v0, v1, v2, v3, v4, v5, v6, v7, bits), &out, i)
                v0 = v1; v1 = v2; v2 = v3; v3 = v4; v4 = v5; v5 = v6; v6 = v7
                i &+= stride
            }
        }
        switch (across, down) {
        case (nil, nil): for r in 0..<h { for k in 0..<n { put(load(d, at &+ r &* stride &+ k &* 8), &out, to &+ r &* stride &+ k &* 8) } }
        case (let t?, nil):
            for r in 0..<h {
                let from = at &+ r &* stride &- 3
                for k in 0..<n { put(between(t, d, from &+ k &* 8, bits), &out, to &+ r &* stride &+ k &* 8) }
            }
        case (nil, let u?):
            for k in 0..<n { let from = at &- 3 &* stride &+ k &* 8; fall(u, k, &out) { load(d, from &+ $0 &* stride) } }
        case (let t?, let u?):
            for k in 0..<n { let from = at &- 3 &* stride &+ k &* 8 &- 3; fall(u, k, &out) { between(t, d, from &+ $0 &* stride, bits) } }
        }
    }

    // MARK: - From around a block

    /// What is around a block: the corner at 48, what is above it behind that, and what is at the left before it, from below.
    typealias Line = InlineArray<128, Int16>

    /// Fills a block of 4 to 32 pixels: with the mean, down, across, along one of six slants, or with a slope.
    static func fill(_ e: inout Line, _ mode: Int, _ n: Int, hasUp: Bool, hasLeft: Bool, _ bits: Int, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        let c = 48, n8 = (n &+ 7) &>> 3
        @inline(__always) func rows(_ d: inout MutableRawSpan, _ f: (Int, Int) -> S) { for y in 0..<n { for k in 0..<n8 { store(f(y, k &* 8), &d, at &+ y &* stride &+ k &* 8) } } }
        /// The mean of two next to each other, and of three.
        @inline(__always) func two(_ s: borrowing RawSpan, _ i: Int) -> S { (load(s, i) &+ load(s, i &+ 1) &+ 1) &>> 1 }
        @inline(__always) func three(_ s: borrowing RawSpan, _ i: Int) -> S { (load(s, i &- 1) &+ load(s, i) &* 2 &+ load(s, i &+ 1) &+ 2) &>> 2 }
        /// Eight numbers of a line from a place on.
        var a = Line(repeating: 0), b = Line(repeating: 0)
        @inline(__always) func make(_ a: inout Line, _ r: Range<Int>, _ f: (borrowing RawSpan, Int) -> S) {
            let s = e.span.bytes
            var m = a.mutableSpan
            var o = m.mutableBytes, i = r.lowerBound
            while i < r.upperBound { store(f(s, i), &o, i); i &+= 8 }
        }
        switch mode {
        case 0:
            var s = 0
            if hasUp { for i in 0..<n { s &+= Int(e[c &+ 1 &+ i]) } }
            if hasLeft { for i in 0..<n { s &+= Int(e[c &- 1 &- i]) } }
            let log = n.trailingZeroBitCount, v = hasUp && hasLeft ? (s &+ n) &>> (log &+ 1) : hasUp || hasLeft ? (s &+ n &>> 1) &>> log : 1 &<< (bits &- 1)
            rows(&d) { _, _ in S(repeating: Int16(truncatingIfNeeded: v)) }
        case 1: let s = e.span.bytes; rows(&d) { _, x in load(s, c &+ 1 &+ x) }
        case 2: rows(&d) { y, _ in S(repeating: e[c &- 1 &- y]) }
        case 3:
            // Down to the left: each row is the one above it, one further.
            make(&a, c + 1..<c + 2 * n) { three($0, $1 &+ 1) }
            let last = e[c + 2 * n]
            a[c + 2 * n - 1] = last
            let s = a.span.bytes
            rows(&d) { y, x in load(s, c &+ 1 &+ y &+ x) }
        case 8:
            make(&a, c + 1..<c + 2 * n) { two($0, $1) }
            make(&b, c + 1..<c + 2 * n) { three($0, $1 &+ 1) }
            let s = a.span.bytes, t = b.span.bytes
            rows(&d) { y, x in load(y & 1 == 0 ? s : t, c &+ 1 &+ y &>> 1 &+ x) }
        case 4:
            make(&a, c - n + 1..<c + n) { three($0, $1) }
            let s = a.span.bytes
            rows(&d) { y, x in load(s, c &- y &+ x) }
        case 5:
            // Two rows go one pixel to the right.
            make(&a, c..<c + n) { two($0, $1) }
            make(&b, c..<c + n) { three($0, $1) }
            for k in 1..<max(n / 2, 2) {
                a[c - k] = (e[c - 2 * k] + 2 * e[c + 1 - 2 * k] + e[c + 2 - 2 * k] + 2) >> 2
                b[c - k] = (e[c - 1 - 2 * k] + 2 * e[c - 2 * k] + e[c + 1 - 2 * k] + 2) >> 2
            }
            let s = a.span.bytes, t = b.span.bytes
            rows(&d) { y, x in load(y & 1 == 0 ? s : t, c &- y &>> 1 &+ x) }
        case 6:
            // Each row goes two pixels to the right. Here the first pixel of the first row is at 64.
            make(&b, c..<c + n) { three($0, $1) }
            for i in 1..<n { a[64 + i] = b[c + i - 1] }
            for i in 0..<n {
                a[64 - 2 * i] = (e[c - i] + e[c - 1 - i] + 1) >> 1
                a[65 - 2 * i] = (e[c - 1 - i] + 2 * e[c - i] + e[c + 1 - i] + 2) >> 2
            }
            let s = a.span.bytes
            rows(&d) { y, x in load(s, 64 &- 2 &* y &+ x) }
        case 7:
            for i in 0..<n {
                let p = Int32(e[c - 1 - i]), q = Int32(e[c - 1 - min(i + 1, n - 1)]), r = Int32(e[c - 1 - min(i + 2, n - 1)])
                a[2 * i] = Int16(truncatingIfNeeded: (p + q + 1) >> 1); a[2 * i + 1] = Int16(truncatingIfNeeded: (p + 2 * q + r + 2) >> 2)
            }
            for i in 2 * n - 2..<3 * n { a[i] = e[c - n] }
            let s = a.span.bytes
            rows(&d) { y, x in load(s, 2 &* y &+ x) }
        default:
            let s = e.span.bytes, corner = e[c], most = Int16(1 << bits - 1)
            rows(&d) { y, x in within(load(s, c &+ 1 &+ x) &+ (e[c &- 1 &- y] &- corner), most) }
        }
    }

    // MARK: - What is added

    /// The sum of numbers times factors, before it is rounded.
    ///
    /// With eight bits all of it fits. With more, it is kept in two halves.
    struct Sum {
        var high: I, low: I
        @inline(__always) static func + (a: Sum, b: Sum) -> Sum { Sum(high: a.high &+ b.high, low: a.low &+ b.low) }
        @inline(__always) static func - (a: Sum, b: Sum) -> Sum { Sum(high: a.high &- b.high, low: a.low &- b.low) }
    }
    /// How numbers are multiplied.
    struct Way {
        let isFine: Bool
        /// The cosine of an angle, of which 32 make a quarter turn.
        @inline(__always) static func cosine(_ k: Int) -> Int32 {
            switch k {
            case 1: 16364; case 2: 16305; case 3: 16207; case 4: 16069; case 5: 15893; case 6: 15679; case 7: 15426; case 8: 15137; case 9: 14811; case 10: 14449; case 11: 14053
            case 12: 13623; case 13: 13160; case 14: 12665; case 15: 12140; case 16: 11585; case 17: 11003; case 18: 10394; case 19: 9760; case 20: 9102; case 21: 8423; case 22: 7723
            case 23: 7005; case 24: 6270; case 25: 5520; case 26: 4756; case 27: 3981; case 28: 3196; case 29: 2404; case 30: 1606; case 31: 804; default: 16384
            }
        }
        @inline(__always) func times(_ a: I, _ f: Int32) -> Sum { isFine ? Sum(high: (a &>> 12) &* f, low: (a & 4095) &* f) : Sum(high: .zero, low: a &* f) }
        @inline(__always) func rounded(_ s: Sum) -> I { isFine ? (s.high &+ ((s.low &+ 8192) &>> 12)) &>> 2 : (s.low &+ 8192) &>> 14 }
        /// Turns two numbers by an angle.
        @inline(__always) func turned(_ a: I, _ b: I, _ k: Int) -> (I, I) {
            let c = Self.cosine(k), s = Self.cosine(32 &- k)
            return (rounded(times(a, c) - times(b, s)), rounded(times(a, s) + times(b, c)))
        }
        /// Their difference and their sum, each times the cosine of an eighth of a turn.
        @inline(__always) func halves(_ a: I, _ b: I) -> (I, I) { (rounded(times(a &- b, 11585)), rounded(times(a &+ b, 11585))) }
    }
    typealias Lanes = InlineArray<32, I>

    /// Frequencies become numbers, for eight rows or columns at once.
    /// - Parameter step: How far apart they are. The larger transforms begin with a smaller one of every other number.
    @inline(__always) private static func four(_ w: Way, _ v: borrowing Lanes, _ step: Int) -> (I, I, I, I) {
        let (b, a) = w.halves(v[0], v[2 &* step]), (c, d) = w.turned(v[step], v[3 &* step], 24)
        return (a &+ d, b &+ c, b &- c, a &- d)
    }
    @inline(__always) private static func eight(_ w: Way, _ v: borrowing Lanes, _ step: Int) -> InlineArray<8, I> {
        let e = four(w, v, 2 &* step)
        let (a, d) = w.turned(v[step], v[7 &* step], 28), (b, c) = w.turned(v[5 &* step], v[3 &* step], 12)
        let s4 = a &+ b, s7 = d &+ c, (s5, s6) = w.halves(d &- c, a &- b)
        return [e.0 &+ s7, e.1 &+ s6, e.2 &+ s5, e.3 &+ s4, e.3 &- s4, e.2 &- s5, e.1 &- s6, e.0 &- s7]
    }
    @inline(__always) private static func sixteen(_ w: Way, _ v: borrowing Lanes, _ step: Int) -> InlineArray<16, I> {
        let e = eight(w, v, 2 &* step)
        let (a8, a15) = w.turned(v[step], v[15 &* step], 30), (a9, a14) = w.turned(v[9 &* step], v[7 &* step], 14)
        let (a10, a13) = w.turned(v[5 &* step], v[11 &* step], 22), (a11, a12) = w.turned(v[13 &* step], v[3 &* step], 6)
        let b8 = a8 &+ a9, b11 = a10 &+ a11, b12 = a12 &+ a13, b15 = a14 &+ a15
        let (b9, b14) = w.turned(a15 &- a14, a8 &- a9, 24), (b10, b13) = w.turned(a10 &- a11, a12 &- a13, 24)
        let c8 = b8 &+ b11, c9 = b9 &+ b10, c14 = b14 &+ b13, c15 = b15 &+ b12
        let (c10, c13) = w.halves(b14 &- b13, b9 &- b10), (c11, c12) = w.halves(b15 &- b12, b8 &- b11)
        return [
            e[0] &+ c15, e[1] &+ c14, e[2] &+ c13, e[3] &+ c12, e[4] &+ c11, e[5] &+ c10, e[6] &+ c9, e[7] &+ c8,
            e[7] &- c8, e[6] &- c9, e[5] &- c10, e[4] &- c11, e[3] &- c12, e[2] &- c13, e[1] &- c14, e[0] &- c15,
        ]
    }
    @inline(__always) private static func thirtyTwo(_ w: Way, _ v: inout Lanes) {
        let e = sixteen(w, v, 2)
        let (a16, a31) = w.turned(v[1], v[31], 31), (a17, a30) = w.turned(v[17], v[15], 15), (a18, a29) = w.turned(v[9], v[23], 23), (a19, a28) = w.turned(v[25], v[7], 7)
        let (a20, a27) = w.turned(v[5], v[27], 27), (a21, a26) = w.turned(v[21], v[11], 11), (a22, a25) = w.turned(v[13], v[19], 19), (a23, a24) = w.turned(v[29], v[3], 3)
        let b16 = a16 &+ a17, b19 = a18 &+ a19, b20 = a20 &+ a21, b23 = a22 &+ a23, b24 = a24 &+ a25, b27 = a26 &+ a27, b28 = a28 &+ a29, b31 = a30 &+ a31
        let (b17, b30) = w.turned(a31 &- a30, a16 &- a17, 28), (b18, b29) = w.turned(a18 &- a19, a28 &- a29, 28)
        let (b21, b26) = w.turned(a27 &- a26, a20 &- a21, 12), (b22, b25) = w.turned(a22 &- a23, a24 &- a25, 12)
        let c16 = b16 &+ b19, c17 = b17 &+ b18, c22 = b21 &+ b22, c23 = b20 &+ b23, c24 = b24 &+ b27, c25 = b25 &+ b26, c30 = b29 &+ b30, c31 = b28 &+ b31
        let (c18, c29) = w.turned(b30 &- b29, b17 &- b18, 24), (c19, c28) = w.turned(b31 &- b28, b16 &- b19, 24)
        let (c20, c27) = w.turned(b20 &- b23, b24 &- b27, 24), (c21, c26) = w.turned(b21 &- b22, b25 &- b26, 24)
        let (d20, d27) = w.halves(c28 &- c27, c19 &- c20), (d21, d26) = w.halves(c29 &- c26, c18 &- c21)
        let (d22, d25) = w.halves(c30 &- c25, c17 &- c22), (d23, d24) = w.halves(c31 &- c24, c16 &- c23)
        let o: InlineArray<16, I> = [
            c24 &+ c31, c25 &+ c30, c26 &+ c29, c27 &+ c28, d27, d26, d25, d24, d23, d22, d21, d20, c19 &+ c20, c18 &+ c21, c17 &+ c22, c16 &+ c23,
        ]
        for k in 0..<16 { v[k] = e[k] &+ o[k]; v[31 &- k] = e[k] &- o[k] }
    }
    /// The same for blocks that were filled from one side, where differences grow with the distance from it.
    @inline(__always) private static func slope(_ w: Way, _ v: inout Lanes, _ log: Int) {
        /// Two numbers turned by an angle, but not rounded yet.
        @inline(__always) func pair(_ a: I, _ b: I, _ k: Int) -> (Sum, Sum) {
            let c = Way.cosine(k), s = Way.cosine(32 &- k)
            return (w.times(a, c) + w.times(b, s), w.times(a, s) - w.times(b, c))
        }
        @inline(__always) func mixed(_ a: (Sum, Sum), _ b: (Sum, Sum)) -> (I, I, I, I) { (w.rounded(a.0 + b.0), w.rounded(a.1 + b.1), w.rounded(a.0 - b.0), w.rounded(a.1 - b.1)) }
        if log == 0 {
            let a = v[0], b = w.times(v[1], 13377), c = v[2], d = v[3]
            let s = w.times(a, 5283) + w.times(c, 15212) + w.times(d, 9929), t = w.times(a, 9929) - w.times(c, 5283) - w.times(d, 15212)
            v[0] = w.rounded(s + b); v[1] = w.rounded(t + b); v[2] = w.rounded(w.times(a &- c &+ d, 13377)); v[3] = w.rounded(s + t - b)
        } else if log == 1 {
            let (x0, x1, x4, x5) = mixed(pair(v[7], v[0], 2), pair(v[3], v[4], 18)), (x2, x3, x6, x7) = mixed(pair(v[5], v[2], 10), pair(v[1], v[6], 26))
            let (y4, y5, y6, y7) = mixed(pair(x4, x5, 8), pair(x7, .zero &- x6, 8))
            let (z3, z2) = w.halves(x0 &- x2, x1 &- x3), (z7, z6) = w.halves(y6, y7)
            v[0] = x0 &+ x2; v[1] = .zero &- y4; v[2] = z6; v[3] = .zero &- z2; v[4] = z3; v[5] = .zero &- z7; v[6] = y5; v[7] = .zero &- (x1 &+ x3)
        } else {
            let (a0, a1, a8, a9) = mixed(pair(v[15], v[0], 1), pair(v[7], v[8], 17)), (a2, a3, a10, a11) = mixed(pair(v[13], v[2], 5), pair(v[5], v[10], 21))
            let (a4, a5, a12, a13) = mixed(pair(v[11], v[4], 9), pair(v[3], v[12], 25)), (a6, a7, a14, a15) = mixed(pair(v[9], v[6], 13), pair(v[1], v[14], 29))
            let b0 = a0 &+ a4, b1 = a1 &+ a5, b2 = a2 &+ a6, b3 = a3 &+ a7, b4 = a0 &- a4, b5 = a1 &- a5, b6 = a2 &- a6, b7 = a3 &- a7
            let (b8, b9, b12, b13) = mixed(pair(a8, a9, 4), pair(a13, .zero &- a12, 4)), (b10, b11, b14, b15) = mixed(pair(a10, a11, 20), pair(a15, .zero &- a14, 20))
            let (c4, c5, c6, c7) = mixed(pair(b4, b5, 8), pair(b7, .zero &- b6, 8)), (c12, c13, c14, c15) = mixed(pair(b12, b13, 8), pair(b15, .zero &- b14, 8))
            let c2 = b0 &- b2, c3 = b1 &- b3, c10 = b8 &- b10, c11 = b9 &- b11
            @inline(__always) func part(_ a: I) -> I { w.rounded(w.times(a, 11585)) }
            v[0] = b0 &+ b2; v[1] = .zero &- (b8 &+ b10); v[2] = c12; v[3] = .zero &- c4
            v[4] = part(c6 &+ c7); v[5] = part(.zero &- (c14 &+ c15)); v[6] = part(c10 &+ c11); v[7] = part(.zero &- (c2 &+ c3))
            v[8] = part(c2 &- c3); v[9] = part(c11 &- c10); v[10] = part(c14 &- c15); v[11] = part(c7 &- c6)
            v[12] = c5; v[13] = .zero &- c13; v[14] = b9 &+ b11; v[15] = .zero &- (b1 &+ b3)
        }
    }
    @inline(__always) private static func transform(_ w: Way, _ v: inout Lanes, _ log: Int, isSlope: Bool) {
        if isSlope { slope(w, &v, log); return }
        switch log {
        case 0: let r = four(w, v, 1); v[0] = r.0; v[1] = r.1; v[2] = r.2; v[3] = r.3
        case 1: let r = eight(w, v, 1); for k in 0..<8 { v[k] = r[k] }
        case 2: let r = sixteen(w, v, 1); for k in 0..<16 { v[k] = r[k] }
        default: thirtyTwo(w, &v)
        }
    }

    /// Rows become columns.
    @inline(__always) private static func turn(_ a: inout InlineArray<8, I>) {
        @inline(__always) func half(_ x: I, _ y: I) -> (I, I) { (I(lowHalf: x.evenHalf, highHalf: y.evenHalf), I(lowHalf: x.oddHalf, highHalf: y.oddHalf)) }
        let (a0, a1) = half(a[0], a[1]), (b0, b1) = half(a[2], a[3]), (c0, c1) = half(a[4], a[5]), (d0, d1) = half(a[6], a[7])
        let (e0, e2) = half(a0, b0), (e1, e3) = half(a1, b1), (f0, f2) = half(c0, d0), (f1, f3) = half(c1, d1)
        (a[0], a[4]) = half(e0, f0); (a[1], a[5]) = half(e1, f1); (a[2], a[6]) = half(e2, f2); (a[3], a[7]) = half(e3, f3)
    }

    /// Adds the numbers of a transform to pixels.
    /// - Parameters:
    ///   - n: How many numbers there are, from `from` on.
    ///   - log: How large it is, as a power of 2 from 4 on.
    ///   - turns: Whether its columns and its rows are of the other kind.
    ///   - room: 2048 numbers. The first half is all zeros, and stays that way.
    static func add(_ numbers: Span<UInt32>, _ from: Int, _ n: Int, _ log: Int, _ turns: (down: Bool, across: Bool), isLossless: Bool, _ bits: Int, _ room: inout [Int32], _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        if isLossless { addExactly(numbers, from, n, bits, &d, at, stride) }
        else if n == 1, numbers[from] & 1023 == 0, !turns.down, !turns.across { addFlat(Int(Int32(bitPattern: numbers[from]) &>> 10), log, bits, &d, at, stride) }
        else if bits == 8 { add(Way(isFine: false), numbers, from, n, log, turns, 255, &room, &d, at, stride) }
        else { add(Way(isFine: true), numbers, from, n, log, turns, Int16(1 &<< bits &- 1), &room, &d, at, stride) }
    }
    @inline(__always) private static func shift(_ log: Int) -> Int { min(log &+ 4, 6) }
    /// There is only an average.
    private static func addFlat(_ v: Int, _ log: Int, _ bits: Int, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        func half(_ v: Int) -> Int { (v &* 11585 &+ 8192) &>> 14 }
        let v = S(repeating: Int16(truncatingIfNeeded: (half(half(v)) &+ 1 &<< (shift(log) &- 1)) &>> shift(log))), most = Int16(1 &<< bits &- 1)
        if log == 0 { for y in 0..<4 { let i = at &+ y &* stride, old = load(d.bytes, i); store(S(lowHalf: within(old &+ v, most).lowHalf, highHalf: old.highHalf), &d, i) }; return }
        for y in 0..<4 &<< log { for x in Swift.stride(from: 0, to: 4 &<< log, by: 8) { let i = at &+ y &* stride &+ x; store(within(load(d.bytes, i) &+ v, most), &d, i) } }
    }
    @inline(__always) private static func add(_ w: Way, _ numbers: Span<UInt32>, _ from: Int, _ n: Int, _ log: Int, _ turns: (down: Bool, across: Bool), _ most: Int16, _ room: inout [Int32], _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        let size = 4 &<< log, down = shift(log), half = Int32(1) &<< Int32(down &- 1)
        var all = room.mutableSpan
        // Columns become rows of 32, since eight rows are made at once.
        var lastX = 0, lastY = 0
        for k in from..<from &+ n {
            let u = numbers[k], x = Int(truncatingIfNeeded: u) & (size &- 1), y = Int(truncatingIfNeeded: u & 1023) &>> (log &+ 2)
            all[x &* 32 &+ y] = Int32(bitPattern: u) &>> 10
            lastX = max(lastX, x); lastY = max(lastY, y)
        }
        var m = all.mutableBytes, v = Lanes(repeating: .zero)
        for y in Swift.stride(from: 0, through: lastY, by: 8) {
            for x in 0...lastX { v[x] = m.bytes.load(fromByteOffset: (x &* 32 &+ y) &* 4, as: I.self); m.storeBytes(of: .zero, toByteOffset: (x &* 32 &+ y) &* 4, as: I.self) }
            transform(w, &v, log, isSlope: turns.across)
            for x in Swift.stride(from: 0, to: size, by: 8) {
                var a = InlineArray<8, I>(repeating: .zero)
                for k in 0..<min(size, 8) { a[k] = v[x &+ k] }
                turn(&a)
                for k in 0..<min(size, 8) { m.storeBytes(of: a[k], toByteOffset: (1024 &+ (y &+ k) &* 32 &+ x) &* 4, as: I.self) }
            }
            for x in 0..<size { v[x] = .zero }
        }
        let rows = min(lastY | 7, size &- 1)
        for x in Swift.stride(from: 0, to: size, by: 8) {
            for y in 0...rows { v[y] = m.bytes.load(fromByteOffset: (1024 &+ y &* 32 &+ x) &* 4, as: I.self) }
            transform(w, &v, log, isSlope: turns.down)
            for y in 0..<size { let i = at &+ y &* stride &+ x; store(within(load(d.bytes, i) &+ S(low: (v[y] &+ half) &>> Int32(down)), most), &d, i) }
            for y in 0..<size { v[y] = .zero }
        }
    }
    /// Adds numbers of which nothing was lost.
    private static func addExactly(_ numbers: Span<UInt32>, _ from: Int, _ n: Int, _ bits: Int, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        var v = InlineArray<16, Int32>(repeating: 0)
        for k in from..<from &+ n { v[Int(truncatingIfNeeded: numbers[k] & 15)] = Int32(bitPattern: numbers[k]) &>> 12 }
        func one(_ i: Int, _ step: Int) {
            var a = v[i], c = v[i &+ step], d = v[i &+ 2 &* step], b = v[i &+ 3 &* step]
            a &+= c; d &-= b
            let e = (a &- d) &>> 1
            b = e &- b; c = e &- c; a &-= b; d &+= c
            v[i] = a; v[i &+ step] = b; v[i &+ 2 &* step] = c; v[i &+ 3 &* step] = d
        }
        for y in 0..<4 { one(y * 4, 1) }
        for x in 0..<4 { one(x, 4) }
        for y in 0..<4 {
            for x in 0..<4 {
                let i = (at + y * stride + x) * 2, p = Int32(d.bytes.load(fromByteOffset: i, as: Int16.self)) &+ v[y * 4 + x]
                d.storeBytes(of: Int16(min(max(p, 0), 1 << Int32(bits) - 1)), toByteOffset: i, as: Int16.self)
            }
        }
    }

    // MARK: - Softer edges

    /// How much an edge is softened.
    struct Softness: Sendable {
        /// How different pixels next to each other can be on one side, how large the step is at the edge, and what is a step at all.
        let limit: Int16, edge: Int16, step: Int16
        init(level: Int, sharpness: Int, bits: Int) {
            var l = level >> (sharpness > 4 ? 2 : sharpness > 0 ? 1 : 0)
            if sharpness > 0 { l = min(l, 9 - sharpness) }
            l = max(l, 1)
            limit = Int16(l << (bits - 8)); edge = Int16((2 * (level + 2) + l) << (bits - 8)); step = Int16((level >> 4) << (bits - 8))
        }
    }
    /// Eight rows of eight numbers. With names, all of them stay in registers.
    struct Eight {
        var a: S, b: S, c: S, d: S, e: S, f: S, g: S, h: S
        /// Rows from memory, some numbers apart.
        @inline(__always) init(_ m: borrowing RawSpan, _ at: Int, _ step: Int) {
            a = load(m, at); b = load(m, at &+ step); c = load(m, at &+ 2 &* step); d = load(m, at &+ 3 &* step)
            e = load(m, at &+ 4 &* step); f = load(m, at &+ 5 &* step); g = load(m, at &+ 6 &* step); h = load(m, at &+ 7 &* step)
        }
        @inline(__always) func store(_ m: inout MutableRawSpan, _ at: Int, _ step: Int) {
            VP9Pixels.store(a, &m, at); VP9Pixels.store(b, &m, at &+ step); VP9Pixels.store(c, &m, at &+ 2 &* step); VP9Pixels.store(d, &m, at &+ 3 &* step)
            VP9Pixels.store(e, &m, at &+ 4 &* step); VP9Pixels.store(f, &m, at &+ 5 &* step); VP9Pixels.store(g, &m, at &+ 6 &* step); VP9Pixels.store(h, &m, at &+ 7 &* step)
        }
        /// Rows become columns: every other number, three times.
        @inline(__always) mutating func turn() {
            @inline(__always) func half(_ x: S, _ y: S) -> (S, S) { (S(x[0], x[2], x[4], x[6], y[0], y[2], y[4], y[6]), S(x[1], x[3], x[5], x[7], y[1], y[3], y[5], y[7])) }
            let (a0, a1) = half(a, b), (b0, b1) = half(c, d), (c0, c1) = half(e, f), (d0, d1) = half(g, h)
            let (e0, e2) = half(a0, b0), (e1, e3) = half(a1, b1), (f0, f2) = half(c0, d0), (f1, f3) = half(c1, d1)
            (a, e) = half(e0, f0); (b, f) = half(e1, f1); (c, g) = half(e2, f2); (d, h) = half(e3, f3)
        }
    }
    @inline(__always) private static func isAny(_ m: S) -> Bool { let a = m.lowHalf | m.highHalf, b = a.lowHalf | a.highHalf; return b[0] | b[1] != 0 }
    /// Everything set where a number is larger than another.
    @inline(__always) private static func over(_ a: S, _ b: Int16) -> S { S.zero.replacing(with: -1, where: a .> S(repeating: b)) }

    /// Softens an edge between the fourth and the fifth of eight pixels, for eight rows or columns.
    /// - Parameters:
    ///   - isWide: Whether three pixels on each side can change instead of two.
    /// - Returns: Whether anything changed, and where it is flat on both sides.
    @inline(__always) private static func soften(_ v: inout Eight, isWide: Bool, _ s: Softness, _ bits: Int) -> (Bool, S) {
        let p3 = v.a, p2 = v.b, p1 = v.c, p0 = v.d, q0 = v.e, q1 = v.f, q2 = v.g, q3 = v.h, dp = (p1 &- p0).size, dq = (q1 &- q0).size
        let m = ~(over((p3 &- p2).size, s.limit) | over((p2 &- p1).size, s.limit) | over(dp, s.limit) | over(dq, s.limit) | over((q2 &- q1).size, s.limit) | over((q3 &- q2).size, s.limit)
            | over((p0 &- q0).size &* 2 &+ (p1 &- q1).size &>> 1, s.edge))
        if !isAny(m) { return (false, .zero) }
        let one = Int16(1) &<< Int16(bits &- 8), most = 256 &* one &- 1, middle = 128 &* one
        var flat = S.zero
        if isWide { flat = m & ~(over(dp, one) | over(dq, one) | over((p2 &- p0).size, one) | over((q2 &- q0).size, one) | over((p3 &- p0).size, one) | over((q3 &- q0).size, one)) }
        if !isWide || isAny(~flat & m) {
            @inline(__always) func limited(_ a: S) -> S { a.limited(0 &- middle, middle &- 1) }
            let isStep = over(dp, s.step) | over(dq, s.step), f = limited((limited(p1 &- q1) & isStep) &+ (q0 &- p0) &* 3) & m
            let a = limited(f &+ 4) &>> 3, b = limited(f &+ 3) &>> 3, c = ((a &+ 1) &>> 1) & ~isStep
            v.d = within(p0 &+ b, most); v.e = within(q0 &- a, most); v.c = within(p1 &+ c, most); v.f = within(q1 &- c, most)
        }
        if isWide, isAny(flat) {
            @inline(__always) func put(_ o: inout S, _ n: S) { o = o & ~flat | n & flat }
            var t = p3 &* 3 &+ p2 &* 2 &+ p1 &+ p0 &+ q0 &+ 4
            put(&v.b, t &>> 3); t = t &+ p1 &- p2 &+ q1 &- p3
            put(&v.c, t &>> 3); t = t &+ p0 &- p1 &+ q2 &- p3
            put(&v.d, t &>> 3); t = t &+ q0 &- p0 &+ q3 &- p3
            put(&v.e, t &>> 3); t = t &+ q1 &- q0 &+ q3 &- p2
            put(&v.f, t &>> 3); t = t &+ q2 &- q1 &+ q3 &- p1
            put(&v.g, t &>> 3)
        }
        return (true, flat)
    }
    /// The widest filter, where all sixteen pixels are flat.
    /// - Parameters:
    ///   - p: The eight before the edge, and `q` those after it, as they were.
    ///   - o: What the other filter made of the four on each side that are nearest to the edge.
    /// - Returns: Whether it is used at all.
    @inline(__always) private static func softenWidely(_ p: inout Eight, _ q: inout Eight, _ o: Eight, _ flat: S, _ bits: Int) -> Bool {
        let one = Int16(1) &<< Int16(bits &- 8), p7 = p.a, p6 = p.b, p5 = p.c, p4 = p.d, p3 = p.e, p2 = p.f, p1 = p.g, p0 = p.h, q0 = q.a, q1 = q.b, q2 = q.c, q3 = q.d, q4 = q.e, q5 = q.f, q6 = q.g, q7 = q.h
        p.f = o.b; p.g = o.c; p.h = o.d; q.a = o.e; q.b = o.f; q.c = o.g
        if !isAny(flat) { return false }
        let m = flat & ~(over((p4 &- p0).size, one) | over((p5 &- p0).size, one) | over((p6 &- p0).size, one) | over((p7 &- p0).size, one)
            | over((q4 &- q0).size, one) | over((q5 &- q0).size, one) | over((q6 &- q0).size, one) | over((q7 &- q0).size, one))
        if !isAny(m) { return false }
        // With twelve bits, a sum needs all 16.
        @inline(__always) func put(_ o: inout S, _ n: S) { o = o & ~m | (n &>> 4 & 0x0FFF) & m }
        var t = p7 &* 7 &+ p6 &* 2 &+ p5 &+ p4 &+ p3
        t = t &+ p2 &+ p1 &+ p0 &+ q0 &+ 8
        put(&p.b, t); t = t &+ p5 &- p6 &+ q1 &- p7
        put(&p.c, t); t = t &+ p4 &- p5 &+ q2 &- p7
        put(&p.d, t); t = t &+ p3 &- p4 &+ q3 &- p7
        put(&p.e, t); t = t &+ p2 &- p3 &+ q4 &- p7
        put(&p.f, t); t = t &+ p1 &- p2 &+ q5 &- p7
        put(&p.g, t); t = t &+ p0 &- p1 &+ q6 &- p7
        put(&p.h, t); t = t &+ q0 &- p0 &+ q7 &- p7
        put(&q.a, t); t = t &+ q1 &- q0 &+ q7 &- p6
        put(&q.b, t); t = t &+ q2 &- q1 &+ q7 &- p5
        put(&q.c, t); t = t &+ q3 &- q2 &+ q7 &- p4
        put(&q.d, t); t = t &+ q4 &- q3 &+ q7 &- p3
        put(&q.e, t); t = t &+ q5 &- q4 &+ q7 &- p2
        put(&q.f, t); t = t &+ q6 &- q5 &+ q7 &- p1
        put(&q.g, t)
        return true
    }

    /// Softens eight columns at an edge that lies.
    /// - Parameter width: How many pixels can change on each side, and one more: 4, 8 or 16.
    static func softenLying(_ d: inout MutableRawSpan, _ at: Int, _ stride: Int, _ width: Int, _ s: Softness, _ bits: Int) {
        var v = Eight(d.bytes, at &- 4 &* stride, stride)
        let (isAny, flat) = width == 4 ? soften(&v, isWide: false, s, bits) : soften(&v, isWide: true, s, bits)
        if !isAny { return }
        if width == 16, self.isAny(flat) {
            var p = Eight(d.bytes, at &- 8 &* stride, stride), q = Eight(d.bytes, at, stride)
            if softenWidely(&p, &q, v, flat, bits) { p.store(&d, at &- 8 &* stride, stride); q.store(&d, at, stride); return }
        }
        store(v.c, &d, at &- 2 &* stride); store(v.d, &d, at &- stride); store(v.e, &d, at); store(v.f, &d, at &+ stride)
        if width > 4 { store(v.b, &d, at &- 3 &* stride); store(v.g, &d, at &+ 2 &* stride) }
    }
    /// Softens eight rows at an edge that stands.
    static func softenStanding(_ d: inout MutableRawSpan, _ at: Int, _ stride: Int, _ width: Int, _ s: Softness, _ bits: Int) {
        var v = Eight(d.bytes, at &- 4, stride)
        v.turn()
        let (isAny, flat) = width == 4 ? soften(&v, isWide: false, s, bits) : soften(&v, isWide: true, s, bits)
        if !isAny { return }
        if width == 16, self.isAny(flat) {
            var p = Eight(d.bytes, at &- 8, stride), q = Eight(d.bytes, at, stride)
            p.turn(); q.turn()
            if softenWidely(&p, &q, v, flat, bits) { p.turn(); q.turn(); p.store(&d, at &- 8, stride); q.store(&d, at, stride); return }
        }
        v.turn()
        v.store(&d, at &- 4, stride)
    }
}
