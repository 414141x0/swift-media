// Film/Blocks.swift
// Pixels: what is guessed from around a block or from other pictures, and what is added to it.

import SIMDKit

/// Rows of up to 16 pixels, as they are guessed. Rows are always masked, so that none has to be checked.
typealias Rows = InlineArray<16, SIMD16<UInt8>>

@inline(__always) func average(_ a: SIMD16<UInt8>, _ b: SIMD16<UInt8>) -> SIMD16<UInt8> { (a | b) &- ((a ^ b) &>> 1) }

enum Blocks {
    typealias B = SIMD16<UInt8>
    typealias W = SIMD16<Int16>

    @inline(__always) static func load(_ d: borrowing RawSpan, _ i: Int) -> B { d.load(fromByteOffset: i, as: B.self) }
    @inline(__always) static func wide(_ b: B) -> W { W(lowHalf: SIMD8(b.lowHalf), highHalf: SIMD8(b.highHalf)) }
    /// The lower halves of all numbers.
    @inline(__always) static func low(_ w: W) -> B { B(lowHalf: SIMD8(low: w.lowHalf), highHalf: SIMD8(low: w.highHalf)) }
    @inline(__always) static func narrow(_ w: W) -> B { B(lowHalf: SIMD8(clamping: w.lowHalf), highHalf: SIMD8(clamping: w.highHalf)) }

    // MARK: - From other pictures

    /// Six pixels in a row, of which those in the middle count most.
    @inline(__always) static func six(_ d: borrowing RawSpan, _ i: Int, _ step: Int) -> W {
        let a = wide(load(d, i &- 2 &* step)) &+ wide(load(d, i &+ 3 &* step)), b = wide(load(d, i &- step)) &+ wide(load(d, i &+ 2 &* step)), c = wide(load(d, i)) &+ wide(load(d, i &+ step))
        return a &+ c &* 20 &- b &* 5
    }
    @inline(__always) static func rounded(_ w: W) -> B { narrow((w &+ 16) &>> 5) }

    /// Brightness from between the pixels at `at`, by quarters of a pixel.
    static func bright(_ d: RawSpan, _ at: Int, _ stride: Int, _ fx: Int, _ fy: Int, _ h: Int, _ out: inout Rows) {
        switch (fx, fy) {
        case (0, 0): for r in 0..<h { out[r & 15] = load(d, at &+ r &* stride) }
        case (_, 0):
            for r in 0..<h {
                let i = at &+ r &* stride, m = rounded(six(d, i, 1))
                out[r & 15] = fx == 2 ? m : average(m, load(d, fx == 1 ? i : i &+ 1))
            }
        case (0, _):
            for r in 0..<h {
                let i = at &+ r &* stride, m = rounded(six(d, i, stride))
                out[r & 15] = fy == 2 ? m : average(m, load(d, fy == 1 ? i : i &+ stride))
            }
        case (2, _), (_, 2):
            // The middle of four pixels: first across, then down.
            var rows = InlineArray<32, W>(repeating: .zero)
            for r in 0..<h &+ 5 { rows[r & 31] = six(d, at &+ (r &- 2) &* stride, 1) }
            for r in 0..<h {
                let a = rows[r & 31] &+ rows[(r &+ 5) & 31], b = rows[(r &+ 1) & 31] &+ rows[(r &+ 4) & 31], c = rows[(r &+ 2) & 31] &+ rows[(r &+ 3) & 31]
                let m = narrow(((((((a &- b) &>> 2) &- b) &+ c) &>> 2) &+ c &+ 32) &>> 6)
                if fx == 2 { out[r & 15] = fy == 2 ? m : average(m, rounded(rows[(r &+ (fy == 1 ? 2 : 3)) & 31])) }
                else { out[r & 15] = average(m, rounded(six(d, at &+ r &* stride &+ (fx == 1 ? 0 : 1), stride))) }
            }
        default:
            for r in 0..<h {
                let i = at &+ r &* stride
                out[r & 15] = average(rounded(six(d, fy == 1 ? i : i &+ stride, 1)), rounded(six(d, fx == 1 ? i : i &+ 1, stride)))
            }
        }
    }
    /// Colour, by eighths of a pixel.
    static func color(_ d: RawSpan, _ at: Int, _ stride: Int, _ fx: Int, _ fy: Int, _ h: Int, _ out: inout Rows) {
        typealias H = SIMD8<UInt16>
        @inline(__always) func row(_ i: Int) -> H { H(truncatingIfNeeded: d.load(fromByteOffset: i, as: SIMD8<UInt8>.self)) }
        if fx | fy == 0 { for r in 0..<h { out[r & 15] = load(d, at &+ r &* stride) }; return }
        let right = UInt16(fx), left = 8 &- right, below = UInt16(fy), above = 8 &- below
        // Across first. Each row is needed twice.
        @inline(__always) func across(_ i: Int) -> H { row(i) &* left &+ row(i &+ 1) &* right }
        var last = across(at)
        for r in 0..<h {
            let next = across(at &+ (r &+ 1) &* stride), v = (last &* above &+ next &* below &+ 32) &>> 6
            out[r & 15] = B(lowHalf: SIMD8<UInt8>(truncatingIfNeeded: v), highHalf: .zero)
            last = next
        }
    }
    static func weigh(_ a: inout Rows, _ h: Int, _ w: Weight, _ shift: Int) {
        let half: Int16 = shift > 0 ? 1 << Int16(shift - 1) : 0, f = Int16(truncatingIfNeeded: w.factor), o = Int16(truncatingIfNeeded: w.offset)
        for r in 0..<h { a[r & 15] = narrow(((wide(a[r & 15]) &* f &+ half) &>> Int16(shift)) &+ o) }
    }
    static func weigh(_ a: inout Rows, _ b: inout Rows, _ h: Int, _ w: Weight, _ x: Weight, _ shift: Int) {
        // The factors of both are never more than 128 together, so there is room for all of it.
        let f = Int16(truncatingIfNeeded: w.factor), g = Int16(truncatingIfNeeded: x.factor), o = Int16(truncatingIfNeeded: (w.offset &+ x.offset &+ 1) &>> 1), half = Int16(1) << Int16(shift)
        for r in 0..<h { a[r & 15] = narrow(((wide(a[r & 15]) &* f &+ wide(b[r & 15]) &* g &+ half) &>> Int16(shift + 1)) &+ o) }
    }
    static func mix(_ a: inout Rows, _ b: inout Rows, _ h: Int) { for r in 0..<h { a[r & 15] = average(a[r & 15], b[r & 15]) } }

    /// Writes the first `w` pixels of each row, which are 2, 4, 8 or 16.
    static func store(_ a: inout Rows, _ p: inout [UInt8], _ at: Int, _ stride: Int, _ w: Int, _ h: Int) {
        var m = p.mutableSpan
        var d = m.mutableBytes
        switch w {
        case 16: for r in 0..<h { d.storeBytes(of: a[r & 15], toByteOffset: at &+ r &* stride, as: B.self) }
        case 8: for r in 0..<h { d.storeBytes(of: a[r & 15].lowHalf, toByteOffset: at &+ r &* stride, as: SIMD8<UInt8>.self) }
        case 4: for r in 0..<h { d.storeBytes(of: a[r & 15].lowHalf.lowHalf, toByteOffset: at &+ r &* stride, as: SIMD4<UInt8>.self) }
        default: for r in 0..<h { d.storeBytes(of: a[r & 15].lowHalf.lowHalf.lowHalf, toByteOffset: at &+ r &* stride, as: SIMD2<UInt8>.self) }
        }
    }

    // MARK: - From around a block

    /// A guess for 16 by 16 pixels of brightness, or 8 by 8 of colour: down, across, their mean, or a slope.
    static func whole(_ p: inout [UInt8], _ at: Int, _ stride: Int, _ n: Int, _ kind: Int, _ hasLeft: Bool, _ hasTop: Bool, below: Bool? = nil) {
        var m = p.mutableSpan
        switch kind {
        case 0: for r in 0..<n { for i in 0..<n { m[at &+ r &* stride &+ i] = m[at &- stride &+ i] } }
        case 1: for r in 0..<n { let v = m[at &+ r &* stride &- 1]; for i in 0..<n { m[at &+ r &* stride &+ i] = v } }
        case 2:
            if n == 16 {
                var s = 0
                if hasTop { for i in 0..<16 { s += Int(m[at - stride + i]) } }
                if hasLeft { for r in 0..<16 { s += Int(m[at + r * stride - 1]) } }
                let v = UInt8(hasTop && hasLeft ? (s + 16) >> 5 : hasTop || hasLeft ? (s + 8) >> 4 : 128)
                for r in 0..<16 { for i in 0..<16 { m[at &+ r &* stride &+ i] = v } }
                return
            }
            // Each quarter of colour has its own.
            for y in 0..<2 {
                let hasLeft = y == 0 ? hasLeft : below ?? hasLeft
                for x in 0..<2 {
                    var top = 0, left = 0
                    if hasTop { for i in 0..<4 { top += Int(m[at - stride + x * 4 + i]) } }
                    if hasLeft { for r in 0..<4 { left += Int(m[at + (y * 4 + r) * stride - 1]) } }
                    let v: Int
                    if x == y { v = hasTop && hasLeft ? (top + left + 4) >> 3 : hasTop ? (top + 2) >> 2 : hasLeft ? (left + 2) >> 2 : 128 }
                    else if x == 1 { v = hasTop ? (top + 2) >> 2 : hasLeft ? (left + 2) >> 2 : 128 }
                    else { v = hasLeft ? (left + 2) >> 2 : hasTop ? (top + 2) >> 2 : 128 }
                    for r in 0..<4 { for i in 0..<4 { m[at + (y * 4 + r) * stride + x * 4 + i] = UInt8(v) } }
                }
            }
        default:
            let h = n / 2
            var dx = 0, dy = 0
            for i in 1...h {
                dx += i * (Int(m[at - stride + h - 1 + i]) - Int(m[at - stride + h - 1 - i]))
                dy += i * (Int(m[at + (h - 1 + i) * stride - 1]) - Int(m[at + (h - 1 - i) * stride - 1]))
            }
            let b = n == 16 ? (5 * dx + 32) >> 6 : (34 * dx + 32) >> 6, c = n == 16 ? (5 * dy + 32) >> 6 : (34 * dy + 32) >> 6
            let a = 16 * (Int(m[at + (n - 1) * stride - 1]) + Int(m[at - stride + n - 1]))
            for r in 0..<n {
                var v = a &+ b &* (1 &- h) &+ c &* (r &- h &+ 1) &+ 16
                for i in 0..<n { m[at &+ r &* stride &+ i] = UInt8(truncatingIfNeeded: min(max(v &>> 5, 0), 255)); v &+= b }
            }
        }
    }

    /// What is around a small block: from the lowest pixel at the left up to the corner, and on to the right above it.
    typealias Edge = InlineArray<32, Int32>
    /// A guess for 4 by 4 or 8 by 8 pixels in one of nine directions, of which the first is down, the second across, and the third is none.
    static func small(_ p: inout [UInt8], _ at: Int, _ stride: Int, _ n: Int, _ kind: Int, _ hasLeft: Bool, _ hasTop: Bool, _ hasCorner: Bool, _ hasRight: Bool) {
        var m = p.mutableSpan, e = Edge(repeating: 128)
        // The corner is at `n`: what is at the left goes down from there, and what is above up.
        if hasLeft { for i in 0..<n { e[(n &- 1 &- i) & 31] = Int32(m[at &+ i &* stride &- 1]) } }
        if hasCorner { e[n & 31] = Int32(m[at &- stride &- 1]) }
        if hasTop {
            for i in 0..<n { e[(n &+ 1 &+ i) & 31] = Int32(m[at &- stride &+ i]) }
            for i in n..<2 * n { e[(n &+ 1 &+ i) & 31] = hasRight ? Int32(m[at &- stride &+ i]) : e[2 * n & 31] }
        }
        if n == 8 { smooth(&e, hasLeft, hasTop, hasCorner) }
        @inline(__always) func top(_ i: Int) -> Int32 { e[(n &+ 1 &+ i) & 31] }
        @inline(__always) func left(_ i: Int) -> Int32 { e[(n &- 1 &- i) & 31] }
        @inline(__always) func two(_ i: Int) -> Int32 { (e[i & 31] &+ e[(i &+ 1) & 31] &+ 1) &>> 1 }
        @inline(__always) func three(_ i: Int) -> Int32 { (e[(i &- 1) & 31] &+ 2 &* e[i & 31] &+ e[(i &+ 1) & 31] &+ 2) &>> 2 }
        @inline(__always) func fill(_ m: inout MutableSpan<UInt8>, _ f: (Int, Int) -> Int32) { for y in 0..<n { for x in 0..<n { m[at &+ y &* stride &+ x] = UInt8(truncatingIfNeeded: f(x, y)) } } }
        switch kind {
        case 0: fill(&m) { x, _ in top(x) }
        case 1: fill(&m) { _, y in left(y) }
        case 2:
            var s: Int32 = 0
            if hasTop { for i in 0..<n { s += top(i) } }
            if hasLeft { for i in 0..<n { s += left(i) } }
            let k = Int32(n), v = hasTop && hasLeft ? (s + k) / (2 * k) : hasTop || hasLeft ? (s + k / 2) / k : 128
            fill(&m) { _, _ in v }
        case 3: fill(&m) { x, y in let i = x &+ y; return i == 2 &* n &- 2 ? (top(i) &+ 3 &* top(i &+ 1) &+ 2) &>> 2 : three(n &+ 2 &+ i) }
        case 4: fill(&m) { x, y in three(n &+ x &- y) }
        case 5:
            fill(&m) { x, y in
                let z = 2 &* x &- y
                return z >= 0 ? z & 1 == 0 ? two(n &+ x &- y &>> 1) : three(n &+ x &- y &>> 1) : z == -1 ? three(n) : three(n &+ 2 &* x &- y &+ 1)
            }
        case 6:
            fill(&m) { x, y in
                let z = 2 &* y &- x
                return z >= 0 ? z & 1 == 0 ? two(n &- 1 &- (y &- x &>> 1)) : three(n &- (y &- x &>> 1)) : z == -1 ? three(n) : three(n &+ x &- 2 &* y &- 1)
            }
        case 7: fill(&m) { x, y in let i = n &+ 1 &+ x &+ y &>> 1; return y & 1 == 0 ? two(i) : three(i &+ 1) }
        default:
            fill(&m) { x, y in
                let z = x &+ 2 &* y, i = y &+ x &>> 1
                if z > 2 &* n &- 3 { return left(n &- 1) }
                if z == 2 &* n &- 3 { return (left(n &- 2) &+ 3 &* left(n &- 1) &+ 2) &>> 2 }
                return z & 1 == 0 ? two(n &- 2 &- i) : three(n &- 2 &- i)
            }
        }
    }
    /// Blocks of 8 by 8 are guessed from what is around them once that has been made softer.
    private static func smooth(_ e: inout Edge, _ hasLeft: Bool, _ hasTop: Bool, _ hasCorner: Bool) {
        let o = e
        @inline(__always) func three(_ i: Int) -> Int32 { (o[(i &- 1) & 31] &+ 2 &* o[i & 31] &+ o[(i &+ 1) & 31] &+ 2) &>> 2 }
        if hasTop {
            for i in 10..<24 { e[i & 31] = three(i) }
            e[9] = hasCorner ? three(9) : (3 &* o[9] &+ o[10] &+ 2) &>> 2
            e[24] = (o[23] &+ 3 &* o[24] &+ 2) &>> 2
        }
        if hasCorner { e[8] = hasLeft && hasTop ? three(8) : hasTop ? (3 &* o[8] &+ o[9] &+ 2) &>> 2 : hasLeft ? (3 &* o[8] &+ o[7] &+ 2) &>> 2 : o[8] }
        if hasLeft {
            for i in 1..<7 { e[i & 31] = three(i) }
            e[7] = hasCorner ? three(7) : (3 &* o[7] &+ o[6] &+ 2) &>> 2
            e[0] = (o[1] &+ 3 &* o[0] &+ 2) &>> 2
        }
    }

    // MARK: - What is added

    @inline(__always) static func turned(_ a: SIMD4<Int32>, _ b: SIMD4<Int32>, _ c: SIMD4<Int32>, _ d: SIMD4<Int32>) -> (SIMD4<Int32>, SIMD4<Int32>, SIMD4<Int32>, SIMD4<Int32>) {
        let p = SIMD8(lowHalf: a, highHalf: b), q = SIMD8(lowHalf: c, highHalf: d)
        let even = SIMD8(lowHalf: p.evenHalf, highHalf: q.evenHalf), odd = SIMD8(lowHalf: p.oddHalf, highHalf: q.oddHalf)
        return (even.evenHalf, odd.evenHalf, even.oddHalf, odd.oddHalf)
    }
    @inline(__always) private static func step4(_ a: SIMD4<Int32>, _ b: SIMD4<Int32>, _ c: SIMD4<Int32>, _ d: SIMD4<Int32>) -> (SIMD4<Int32>, SIMD4<Int32>, SIMD4<Int32>, SIMD4<Int32>) {
        let e = a &+ c, f = a &- c, g = (b &>> 1) &- d, h = b &+ (d &>> 1)
        return (e &+ h, f &+ g, f &- g, e &- h)
    }
    @inline(__always) private static func add4(_ d: inout MutableRawSpan, _ i: Int, _ v: SIMD4<Int32>) {
        let p = SIMD4<Int32>(truncatingIfNeeded: d.bytes.load(fromByteOffset: i, as: SIMD4<UInt8>.self)) &+ v
        d.storeBytes(of: SIMD4<UInt8>(truncatingIfNeeded: p.clamped(lowerBound: .zero, upperBound: SIMD4(repeating: 255))), toByteOffset: i, as: SIMD4<UInt8>.self)
    }
    /// Adds 4 by 4 frequencies to pixels, and forgets them.
    static func add4(_ c: inout InlineArray<512, Int16>, _ from: Int, _ p: inout [UInt8], _ at: Int, _ stride: Int) {
        var m = p.mutableSpan
        var d = m.mutableBytes
        @inline(__always) func row(_ i: Int) -> SIMD4<Int32> {
            let k = from &+ i &* 4
            return SIMD4(Int32(c[k & 511]), Int32(c[(k &+ 1) & 511]), Int32(c[(k &+ 2) & 511]), Int32(c[(k &+ 3) & 511]))
        }
        let t = turned(row(0), row(1), row(2), row(3)), u = step4(t.0, t.1, t.2, t.3), w = turned(u.0, u.1, u.2, u.3), v = step4(w.0, w.1, w.2, w.3)
        for k in 0..<16 { c[(from &+ k) & 511] = 0 }
        add4(&d, at, (v.0 &+ 32) &>> 6); add4(&d, at &+ stride, (v.1 &+ 32) &>> 6)
        add4(&d, at &+ 2 &* stride, (v.2 &+ 32) &>> 6); add4(&d, at &+ 3 &* stride, (v.3 &+ 32) &>> 6)
    }

    typealias E = SIMD8<Int16>
    typealias Eight = InlineArray<8, E>
    @inline(__always) static func turn8(_ a: inout Eight) {
        // Every other one, three times.
        @inline(__always) func half(_ x: E, _ y: E) -> (E, E) { (E(lowHalf: x.evenHalf, highHalf: y.evenHalf), E(lowHalf: x.oddHalf, highHalf: y.oddHalf)) }
        let (a0, a1) = half(a[0], a[1]), (b0, b1) = half(a[2], a[3]), (c0, c1) = half(a[4], a[5]), (d0, d1) = half(a[6], a[7])
        let (e0, e2) = half(a0, b0), (e1, e3) = half(a1, b1), (f0, f2) = half(c0, d0), (f1, f3) = half(c1, d1)
        (a[0], a[4]) = half(e0, f0); (a[1], a[5]) = half(e1, f1); (a[2], a[6]) = half(e2, f2); (a[3], a[7]) = half(e3, f3)
    }
    @inline(__always) private static func step8(_ s: inout Eight) {
        let a0 = s[0] &+ s[4], a2 = s[0] &- s[4], a4 = (s[2] &>> 1) &- s[6], a6 = (s[6] &>> 1) &+ s[2]
        let b0 = a0 &+ a6, b2 = a2 &+ a4, b4 = a2 &- a4, b6 = a0 &- a6
        let a1 = s[5] &- s[3] &- s[7] &- (s[7] &>> 1), a3 = s[1] &+ s[7] &- s[3] &- (s[3] &>> 1)
        let a5 = s[7] &- s[1] &+ s[5] &+ (s[5] &>> 1), a7 = s[3] &+ s[5] &+ s[1] &+ (s[1] &>> 1)
        let b1 = (a7 &>> 2) &+ a1, b3 = a3 &+ (a5 &>> 2), b5 = (a3 &>> 2) &- a5, b7 = a7 &- (a1 &>> 2)
        s[0] = b0 &+ b7; s[7] = b0 &- b7; s[1] = b2 &+ b5; s[6] = b2 &- b5; s[2] = b4 &+ b3; s[5] = b4 &- b3; s[3] = b6 &+ b1; s[4] = b6 &- b1
    }
    /// The same for 8 by 8.
    static func add8(_ c: inout InlineArray<512, Int16>, _ from: Int, _ p: inout [UInt8], _ at: Int, _ stride: Int) {
        var m = p.mutableSpan
        var d = m.mutableBytes, s = Eight(repeating: .zero)
        for r in 0..<8 { for i in 0..<8 { let k = (from &+ r &* 8 &+ i) & 511; s[r & 7][i] = c[k]; c[k] = 0 } }
        turn8(&s); step8(&s); turn8(&s); step8(&s)
        for r in 0..<8 {
            let i = at &+ r &* stride
            let v = E(truncatingIfNeeded: d.bytes.load(fromByteOffset: i, as: SIMD8<UInt8>.self)) &+ ((s[r & 7] &+ 32) &>> 6)
            d.storeBytes(of: SIMD8<UInt8>(truncatingIfNeeded: v.clamped(lowerBound: .zero, upperBound: E(repeating: 255))), toByteOffset: i, as: SIMD8<UInt8>.self)
        }
    }
    /// Adds the same to all of 4 by 4 or 8 by 8 pixels, for which only the first number isn't 0.
    static func addFlat(_ v: Int, _ p: inout [UInt8], _ at: Int, _ stride: Int, _ n: Int) {
        var m = p.mutableSpan
        var d = m.mutableBytes
        let v = (v + 32) >> 6
        if n == 4 { for r in 0..<4 { add4(&d, at &+ r &* stride, SIMD4(repeating: Int32(v))) }; return }
        for r in 0..<8 {
            let i = at &+ r &* stride, w = E(truncatingIfNeeded: d.bytes.load(fromByteOffset: i, as: SIMD8<UInt8>.self)) &+ Int16(truncatingIfNeeded: v)
            d.storeBytes(of: SIMD8<UInt8>(truncatingIfNeeded: w.clamped(lowerBound: .zero, upperBound: E(repeating: 255))), toByteOffset: i, as: SIMD8<UInt8>.self)
        }
    }
}
