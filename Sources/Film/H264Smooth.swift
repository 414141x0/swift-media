// Film/H264Smooth.swift
// Makes the edges between blocks softer where they would be seen, which is done once the row of blocks below is there.

import SIMDKit

extension Blocks {
    /// Four pixels at each side of an edge, 16 along it: from the farthest at the one side to the farthest at the other.
    typealias Sides<T: SIMDScalar> = InlineArray<8, SIMD16<T>>

    /// Loads eight pixels across an edge that goes down, for 16 rows.
    @inline(__always) static func loadAcross<T: H264Number>(_ d: borrowing RawSpan, _ at: Int, _ stride: Int, _ count: Int, _ s: inout Sides<T>) {
        @inline(__always) func pair(_ r: Int) -> SIMD16<T> { SIMD16(lowHalf: T.load8(d, at &- 4 &+ (r < count ? r : 0) &* stride), highHalf: T.load8(d, at &- 4 &+ (r &+ 1 < count ? r &+ 1 : 0) &* stride)) }
        for k in 0..<8 { s[k] = pair(k &* 2) }
        thrice(&s)
    }
    /// Every other one of 128 numbers, three times: rows become columns.
    @inline(__always) static func thrice<T: SIMDScalar>(_ s: inout Sides<T>) {
        typealias B = SIMD16<T>
        @inline(__always) func half(_ x: B, _ y: B) -> (B, B) { (B(lowHalf: x.evenHalf, highHalf: y.evenHalf), B(lowHalf: x.oddHalf, highHalf: y.oddHalf)) }
        let (a0, a1) = half(s[0], s[1]), (b0, b1) = half(s[2], s[3]), (c0, c1) = half(s[4], s[5]), (d0, d1) = half(s[6], s[7])
        let (e0, e2) = half(a0, b0), (e1, e3) = half(a1, b1), (f0, f2) = half(c0, d0), (f1, f3) = half(c1, d1)
        (s[0], s[4]) = half(e0, f0); (s[1], s[5]) = half(e1, f1); (s[2], s[6]) = half(e2, f2); (s[3], s[7]) = half(e3, f3)
    }
    /// Writes them again: columns become rows.
    @inline(__always) static func storeAcross<T: H264Number>(_ d: inout MutableRawSpan, _ at: Int, _ stride: Int, _ count: Int, _ s: inout Sides<T>) {
        // The number of each of the 128 has seven bits, of which every other one takes the last to the front. Three times were done.
        thrice(&s)
        var t = s
        for i in 0..<4 { t[i] = SIMD16(lowHalf: s[2 &* i].evenHalf, highHalf: s[2 &* i &+ 1].evenHalf); t[i &+ 4] = SIMD16(lowHalf: s[2 &* i].oddHalf, highHalf: s[2 &* i &+ 1].oddHalf) }
        for k in 0..<count / 2 { let v = t[k & 7], i = at &- 4 &+ 2 &* k &* stride; T.store8(v.lowHalf, &d, i); T.store8(v.highHalf, &d, i &+ stride) }
    }
    /// All bits where `a` is less than `b`.
    @inline(__always) static func less<L: H264Lane>(_ a: SIMD16<L>, _ b: SIMD16<L>) -> SIMD16<L> { (a &- b) &>> L(truncatingIfNeeded: L.bitWidth &- 1) }
    @inline(__always) static func pick<L: H264Lane>(_ m: SIMD16<L>, _ a: SIMD16<L>, _ b: SIMD16<L>) -> SIMD16<L> { a & m | b & ~m }

    /// Smooths brightness, or colour, along 16 pixels. Returns whether anything has to change.
    @inline(__always) static func smooth<T: H264Number, L: H264Lane>(_ s: inout Sides<T>, _ e: Edge4, _ isColor: Bool, _ bits: Int, _ lane: L.Type) -> Bool {
        typealias W = SIMD16<L>
        @inline(__always) func distance(_ a: W, _ b: W) -> W { L.distance(a, b) }
        @inline(__always) func low(_ v: W) -> SIMD16<T> { T.low(v) }
        @inline(__always) func narrow(_ v: W) -> SIMD16<T> { T.narrow(v, bits) }
        @inline(__always) func limit(_ v: W, _ l: W) -> W { L.limit(v, 0 &- l, l) }
        let p2 = T.wide(s[1], L.self), p1 = T.wide(s[2], L.self), p0 = T.wide(s[3], L.self), q0 = T.wide(s[4], L.self), q1 = T.wide(s[5], L.self), q2 = T.wide(s[6], L.self)
        let a = W(repeating: L(truncatingIfNeeded: e.alpha)), b = W(repeating: L(truncatingIfNeeded: e.beta))
        let isEdge = less(distance(p0, q0), a) & less(distance(p1, p0), b) & less(distance(q1, q0), b)
        if isEdge.wrappedSum() == 0 { return false }
        if e.isStrong {
            if isColor {
                s[3] = low(pick(isEdge, (p1 &+ p1 &+ p0 &+ q1 &+ 2) &>> 2, p0)); s[4] = low(pick(isEdge, (q1 &+ q1 &+ q0 &+ p1 &+ 2) &>> 2, q0))
                return true
            }
            let p3 = T.wide(s[0], L.self), q3 = T.wide(s[7], L.self), isNear = less(distance(p0, q0), (a &>> 2) &+ 2), sum = p0 &+ q0
            let p = isNear & less(distance(p2, p0), b), q = isNear & less(distance(q2, q0), b)
            s[3] = low(pick(isEdge, pick(p, (p2 &+ 2 &* p1 &+ 2 &* sum &+ q1 &+ 4) &>> 3, (2 &* p1 &+ p0 &+ q1 &+ 2) &>> 2), p0))
            s[2] = low(pick(isEdge & p, (p2 &+ p1 &+ sum &+ 2) &>> 2, p1))
            s[1] = low(pick(isEdge & p, (2 &* p3 &+ 3 &* p2 &+ p1 &+ sum &+ 4) &>> 3, p2))
            s[4] = low(pick(isEdge, pick(q, (q2 &+ 2 &* q1 &+ 2 &* sum &+ p1 &+ 4) &>> 3, (2 &* q1 &+ q0 &+ p1 &+ 2) &>> 2), q0))
            s[5] = low(pick(isEdge & q, (q2 &+ q1 &+ sum &+ 2) &>> 2, q1))
            s[6] = low(pick(isEdge & q, (2 &* q3 &+ 3 &* q2 &+ q1 &+ sum &+ 4) &>> 3, q2))
            return true
        }
        let limits = L.wide(e.limits), isOn = isEdge & ~(limits &>> 15), l = limits & isOn
        if isColor {
            let d = limit((((q0 &- p0) &<< 2) &+ (p1 &- q1) &+ 4) &>> 3, (l &+ 1) & isOn)
            s[3] = narrow(p0 &+ d); s[4] = narrow(q0 &- d)
            return true
        }
        let p = less(distance(p2, p0), b) & isOn, q = less(distance(q2, q0), b) & isOn, middle = (p0 &+ q0 &+ 1) &>> 1
        // What is less than a limit is -1, which makes it one larger.
        let d = limit((((q0 &- p0) &<< 2) &+ (p1 &- q1) &+ 4) &>> 3, l &- p &- q)
        s[2] = low(p1 &+ (limit((p2 &+ middle &- (p1 &<< 1)) &>> 1, l) & p))
        s[5] = low(q1 &+ (limit((q2 &+ middle &- (q1 &<< 1)) &>> 1, l) & q))
        s[3] = narrow(p0 &+ d); s[4] = narrow(q0 &- d)
        return true
    }
    /// How an edge is smoothed: how much the pixels next to it may differ, how much they can change, or -1 where nothing is done, and whether it is
    /// between blocks that were made from what is around them.
    struct Edge4 { var isOn = false, alpha = 0, beta = 0, limits = W.zero, isStrong = false }
    /// Rows become columns, and columns rows.
    @inline(__always) static func turn16(_ s: inout Rows) {
        for _ in 0..<4 {
            var t = Rows(repeating: .zero)
            for i in 0..<8 { let a = s[(2 &* i) & 15], b = s[(2 &* i &+ 1) & 15]; t[i] = B(lowHalf: a.evenHalf, highHalf: b.evenHalf); t[(i &+ 8) & 15] = B(lowHalf: a.oddHalf, highHalf: b.oddHalf) }
            s = t
        }
    }
    /// Smooths the edges of a block that go down, all at once: each needs what the one before has changed.
    static func smoothDown(_ p: inout [UInt8], _ at: Int, _ stride: Int, _ edges: inout InlineArray<4, Edge4>) {
        var m = p.mutableSpan
        var d = m.mutableBytes, s = Rows(repeating: .zero), t = Sides<UInt8>(repeating: .zero), hasChanged = false
        for r in 0..<16 { s[r] = load(d.bytes, at &- 4 &+ r &* stride) }
        turn16(&s)
        // The last four columns are only there for the last edge.
        let hasLast = edges[3].isOn
        if hasLast { loadAcross(d.bytes, at &+ 12, stride, 16, &t) }
        var last = InlineArray<4, B>(repeating: .zero)
        if hasLast { for k in 0..<4 { last[k] = t[k &+ 4] } }
        for e in 0..<4 where edges[e].isOn {
            for k in 0..<8 { t[k] = e == 3 && k > 3 ? last[k & 3] : s[(e &* 4 &+ k) & 15] }
            if !smooth(&t, edges[e], false, 8, Int16.self) { continue }
            hasChanged = true
            for k in 1..<7 { if e == 3 && k > 3 { last[k & 3] = t[k] } else { s[(e &* 4 &+ k) & 15] = t[k] } }
        }
        if !hasChanged { return }
        turn16(&s)
        for r in 0..<16 { d.storeBytes(of: s[r], toByteOffset: at &- 4 &+ r &* stride, as: B.self) }
        if !hasLast { return }
        // The same with 64, whose numbers have six bits.
        for _ in 0..<4 {
            let a = last
            for i in 0..<2 { last[i] = B(lowHalf: a[2 &* i].evenHalf, highHalf: a[2 &* i &+ 1].evenHalf); last[i &+ 2] = B(lowHalf: a[2 &* i].oddHalf, highHalf: a[2 &* i &+ 1].oddHalf) }
        }
        let all: InlineArray<4, SIMD4<UInt32>> = [(joined(last[0])), (joined(last[1])), (joined(last[2])), (joined(last[3]))]
        for r in 0..<16 { d.storeBytes(of: all[(r &>> 2) & 3][r & 3], toByteOffset: at &+ 12 &+ r &* stride, as: UInt32.self) }
    }
    /// Four bytes at a time.
    @inline(__always) static func joined(_ b: B) -> SIMD4<UInt32> {
        typealias U = SIMD4<UInt32>
        return U(truncatingIfNeeded: b.evenHalf.evenHalf) | U(truncatingIfNeeded: b.oddHalf.evenHalf) &<< 8 | U(truncatingIfNeeded: b.evenHalf.oddHalf) &<< 16 | U(truncatingIfNeeded: b.oddHalf.oddHalf) &<< 24
    }
    /// Smooths an edge of a block.
    @inline(__always) static func smooth<T: H264Number, L: H264Lane>(_ p: inout [T], _ at: Int, _ stride: Int, isDown: Bool, _ e: Edge4, _ isColor: Bool, _ count: Int, _ bits: Int, _ lane: L.Type) {
        var m = p.mutableSpan
        var d = m.mutableBytes, s = Sides<T>(repeating: .zero)
        if isDown {
            loadAcross(d.bytes, at, stride, count, &s)
            if smooth(&s, e, isColor, bits, lane) { storeAcross(&d, at, stride, count, &s) }
            return
        }
        let first = isColor ? 2 : 0
        for k in first..<8 &- first { s[k & 7] = T.load16(d.bytes, at &+ (k &- 4) &* stride) }
        if !smooth(&s, e, isColor, bits, lane) { return }
        if isColor { for k in 3..<5 { T.store8(s[k & 7].lowHalf, &d, at &+ (k &- 4) &* stride) }; return }
        for k in 1..<7 { T.store16(s[k & 7], &d, at &+ (k &- 4) &* stride) }
    }
}

extension H264Blocks {
    /// How soft the edges of a block are, for its small blocks from the first on, a bit for each: against what is at the left, and above.
    /// Those with numbers at a side are the softer ones, then those that come from different places.
    struct Edges { var left: UInt16 = 0, top: UInt16 = 0 }

    /// Smooths all edges of a row of blocks.
    mutating func smooth(_ y: Int) { for x in 0..<wide { smooth(x, y) } }
    private mutating func smooth(_ x: Int, _ y: Int) {
        let at = y &* wide &+ x
        guard parts[at] >= 0 else { return }
        let how = smoothing[Int(parts[at])]
        if how.kind == 1 { return }
        let p = layout.start &+ y &* 16 &* layout.stride &+ x &* 16, c = layout.colorStart &+ y &* 4 &* down &* layout.colorStride &+ x &* 4 &* across
        let isIntra = kinds[at].isIntra, n = numbered[at], shift = isCut ? 1 : 0, half = wide &* 2, q = y &* 2 &* half &+ x &* 2, v = y &* 8 &* half &+ x &* 4
        var two = Edges(), one = Edges()
        if !isIntra {
            two.left = n | n &<< 1 & 0xEEEE | (x > 0 ? numbered[at &- 1] &>> 3 & 0x1111 : 0)
            two.top = n | n &<< 4 | (y > 0 ? numbered[at &- wide] &>> 12 : 0)
            if flags[at] & 16 != 0, x == 0 || flags[at &- 1] & 16 != 0, y == 0 || flags[at &- wide] & 16 != 0 {
                if x > 0, isApart(q, q &- 2, v, v &- 4, shift) { one.left = 0x1111 }
                if y > 0, isApart(q, q &- 2 &* half, v, v &- 8 &* half, shift) { one.top = 0xF }
                // Nothing to be seen is what most blocks have.
                if n == 0, two.left & 0x1111 | two.top & 0xF | one.left | one.top == 0, x == 0 || !kinds[at &- 1].isIntra, y == 0 || !kinds[at &- wide].isIntra { return }
            } else { one = different(x, y, hasLeft: x > 0, hasTop: y > 0, shift) }
        }
        smooth(at, x, y, p, c, how, two, one)
    }
    private mutating func smooth(_ at: Int, _ x: Int, _ y: Int, _ p: Int, _ c: Int, _ how: (kind: Int, alpha: Int, beta: Int, colors: SIMD2<Int>), _ two: Edges, _ one: Edges) {
        let scale = Int(scales[at]), isIntra = kinds[at].isIntra, step = flags[at] & 8 != 0 ? 2 : 1
        for isDown in [true, false] {
            let other = isDown ? at &- 1 : at &- wide, along = isDown ? 4 : 4 &* layout.stride, colorAlong = isDown ? 4 : 4 &* layout.colorStride
            var all = InlineArray<4, Blocks.Edge4>(repeating: Blocks.Edge4()), count = 0, marks = InlineArray<4, Mark?>(repeating: nil)
            // Colours always have the smaller blocks, so where they have as many rows as pixels, there are edges that brightness doesn't have.
            for e in stride(from: 0, to: 4, by: isDown || down == 2 || isAlike ? step : 1) {
                var near = scale, isStrong = false, isMiddle = false
                if e == 0 {
                    guard isDown ? x > 0 : y > 0, parts[other] >= 0, how.kind != 2 || parts[other] == parts[at] else { continue }
                    near = Int(scales[other]); isStrong = isIntra || kinds[other].isIntra
                    // Between lines of a half, that are farther away from each other, edges are never as strong.
                    if isStrong, isCut, !isDown { isStrong = false; isMiddle = true }
                }
                var b = 0, a = 0
                if !isIntra, !isStrong, !isMiddle {
                    @inline(__always) func bits(_ m: Edges) -> Int {
                        if !isDown { return Int(m.top &>> UInt16(4 &* e)) & 15 }
                        let v = Int(m.left &>> UInt16(e)) & 0x1111
                        return (v | v &>> 3 | v &>> 6 | v &>> 9) & 15
                    }
                    b = bits(two); a = bits(one)
                    if a | b == 0 { continue }
                }
                let m = Mark(near: near, two: b, one: a, isStrong: isStrong)
                if e & (step &- 1) == 0 {
                    all[e] = edge(0, scale, m, how, 4)
                    if all[e].isOn { count &+= 1 }
                    if isAlike { marks[e] = m }
                }
                if !hasColor || isAlike { continue }
                let i: Int
                if isDown || down == 2 { if e & 1 != 0 { continue }; i = e / 2 } else { i = e }
                for k in 1..<3 {
                    let g = edge(k, scale, m, how, isDown ? down : 2)
                    if g.isOn { N.smooth(&planes[k], c &+ i &* colorAlong, layout.colorStride, isDown: isDown, g, true, isDown ? 4 &* down : 8, self.bits(1)) }
                }
            }
            smooth(0, p, along, isDown, &all, count)
            if isAlike {
                for k in 1..<3 {
                    count = 0
                    for e in 0..<4 { all[e] = marks[e].map { edge(k, scale, $0, how, 4) } ?? Blocks.Edge4(); if all[e].isOn { count &+= 1 } }
                    smooth(k, p, along, isDown, &all, count)
                }
            }
        }
    }
    /// Smooths all edges of a block that go in one direction, in brightness or a colour with as many numbers.
    @inline(__always) private mutating func smooth(_ c: Int, _ p: Int, _ along: Int, _ isDown: Bool, _ all: inout InlineArray<4, Blocks.Edge4>, _ count: Int) {
        if isDown, count > 1 { N.smoothDown(&planes[c], p, layout.stride, &all, bits(c)) }
        else if count > 0 { for e in 0..<4 where all[e].isOn { N.smooth(&planes[c], p &+ e &* along, layout.stride, isDown: isDown, all[e], false, 16, bits(c)) } }
    }
    /// What is known of an edge: how coarse what is at the other side is, and see `edge`.
    struct Mark { var near: Int, two: Int, one: Int, isStrong: Bool }
    /// The same edge for brightness, or for a colour.
    /// - Parameter scale: How coarse its block is.
    @inline(__always) mutating func edge(_ c: Int, _ scale: Int, _ m: Mark, _ how: (kind: Int, alpha: Int, beta: Int, colors: SIMD2<Int>), _ size: Int) -> Blocks.Edge4 {
        let more = 6 &* (bits(0) &- 8), depth = bits(c)
        if c == 0 { return Self.edge((scale &+ m.near &+ 1) &>> 1 &- more, how.alpha, how.beta, m.two, m.one, m.isStrong, size, depth) }
        let o = how.colors[c &- 1] &- more, least = -6 &* (depth &- 8)
        @inline(__always) func own(_ s: Int) -> Int { let q = min(max(s &+ o, least), 51); return q < 0 ? q : Int(H264Tables.colorScale[q]) }
        return Self.edge((own(scale) &+ own(m.near) &+ 1) &>> 1, how.alpha, how.beta, m.two, m.one, m.isStrong, size, depth)
    }
    /// - Parameters:
    ///   - two: Which of four parts have numbers at a side, and with `one`, which come from different places. Without any it is an edge
    ///     between pixels that were guessed from others around them.
    ///   - size: How many pixels such a part has.
    @inline(__always) static func edge(_ scale: Int, _ a: Int, _ b: Int, _ two: Int, _ one: Int, _ isStrong: Bool, _ size: Int, _ bits: Int) -> Blocks.Edge4 {
        typealias W = Blocks.W
        let i = min(max(scale &+ a, 0), 51), alpha = Int(H264Tables.alpha[i]) &<< (bits &- 8), beta = Int(H264Tables.beta[min(max(scale &+ b, 0), 51)]) &<< (bits &- 8)
        if alpha == 0 || beta == 0 { return Blocks.Edge4() }
        @inline(__always) func limit(_ k: Int) -> W { W(repeating: Int16(H264Tables.limits[i &* 4 &+ k]) &<< Int16(truncatingIfNeeded: bits &- 8)) }
        var limits = W(repeating: 0)
        if two | one == 0 { if !isStrong { limits = limit(3) } } else {
            let place = size == 4 ? W(1, 1, 1, 1, 2, 2, 2, 2, 4, 4, 4, 4, 8, 8, 8, 8) : size == 2 ? W(1, 1, 2, 2, 4, 4, 8, 8, 0, 0, 0, 0, 0, 0, 0, 0) : W(1, 2, 4, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            let isTwo = Blocks.less(.zero, W(repeating: Int16(two)) & place), isOne = Blocks.less(.zero, W(repeating: Int16(one)) & place)
            limits = Blocks.pick(isTwo, limit(2), Blocks.pick(isOne, limit(1), W(repeating: -1)))
        }
        return Blocks.Edge4(isOn: true, alpha: alpha, beta: beta, limits: limits, isStrong: isStrong)
    }

    /// Whether two pieces come from different places.
    /// - Parameters:
    ///   - p: The numbers of their quarters, and `v` and `w` those of their small blocks.
    ///   - shift: 1 if they have every other line, of which half as many are as far.
    @inline(__always) mutating func isApart(_ p: Int, _ q: Int, _ v: Int, _ w: Int, _ shift: Int) -> Bool {
        let all = wide &* high &* 4
        let a0 = motion.pictures[p], a1 = motion.pictures[p &+ all], b0 = motion.pictures[q], b1 = motion.pictures[q &+ all]
        @inline(__always) func far(_ i: Int, _ j: Int) -> Bool {
            let a = motion.vectors[i], b = motion.vectors[j], d = Int(a.x) &- Int(b.x), e = (Int(a.y) &- Int(b.y)) &<< shift
            return UInt(bitPattern: d &+ 3) > 6 || UInt(bitPattern: e &+ 3) > 6
        }
        let u = all &* 4, isStraight = a0 == b0 && a1 == b1, isCrossed = a0 == b1 && a1 == b0
        if isStraight, !(far(v, w) || far(v &+ u, w &+ u)) { return false }
        return !(isCrossed && !(far(v, w &+ u) || far(v &+ u, w)))
    }
    /// Which small blocks of a block come from another picture than those at the left and above, or from farther than a pixel away.
    mutating func different(_ x: Int, _ y: Int, hasLeft: Bool, hasTop: Bool, _ shift: Int) -> Edges {
        let half = wide &* 2, all = wide &* high &* 4, q = y &* 2 &* half &+ x &* 2, pictures = motion.pictures.span, vectors = motion.vectors.span.bytes
        var isOther = Edges(), isStraight = Edges(), isCrossed = Edges(), isEither = Edges()
        for k in 0..<4 {
            // Quarters against what is at their left and above, and against themselves.
            let i = k & 1, j = k &>> 1, a = q &+ j &* half &+ i, a0 = pictures[a], a1 = pictures[a &+ all]
            let row = UInt16(0x11) &<< UInt16(8 &* j &+ 2 &* i), column = UInt16(3) &<< UInt16(8 &* j &+ 2 &* i)
            if a0 == a1 { isEither.left |= row &<< 1; isEither.top |= column &<< 4 } else { isStraight.left |= row &<< 1; isStraight.top |= column &<< 4 }
            if i > 0 || hasLeft {
                let b0 = pictures[a &- 1], b1 = pictures[a &- 1 &+ all]
                if a0 == b0, a1 == b1 { if a0 == a1 { isEither.left |= row } else { isStraight.left |= row } } else if a0 == b1, a1 == b0 { isCrossed.left |= row } else { isOther.left |= row }
            }
            if j > 0 || hasTop {
                let b0 = pictures[a &- half], b1 = pictures[a &- half &+ all]
                if a0 == b0, a1 == b1 { if a0 == a1 { isEither.top |= column } else { isStraight.top |= column } } else if a0 == b1, a1 == b0 { isCrossed.top |= column } else { isOther.top |= column }
            }
        }
        let first = y &* 8 &* half &+ x &* 4
        let same = Self.far(vectors, first, half &* 2, hasTop, 0, shift), second = Self.far(vectors, first, half &* 2, hasTop, all &* 4, shift)
        var e = Edges(left: isOther.left | isStraight.left & (same.left | second.left), top: isOther.top | isStraight.top & (same.top | second.top))
        if isCrossed.left | isCrossed.top | isEither.left | isEither.top != 0 {
            let u = Self.far(vectors, first, half &* 2, hasTop, 0, shift, against: all &* 4), v = Self.far(vectors, first, half &* 2, hasTop, all &* 4, shift, against: 0), l = u.left | v.left, t = u.top | v.top
            e.left |= isCrossed.left & l | isEither.left & l & (same.left | second.left)
            e.top |= isCrossed.top & t | isEither.top & t & (same.top | second.top)
        }
        return e
    }
    /// Which small blocks have moved more than a pixel away from their neighbours, in the list that begins at `list`.
    @inline(__always) private static func far(_ d: borrowing RawSpan, _ first: Int, _ row: Int, _ hasTop: Bool, _ list: Int, _ shift: Int, against other: Int? = nil) -> Edges {
        typealias V = SIMD8<Int16>
        let b = other ?? list
        @inline(__always) func load(_ i: Int) -> V { d.load(fromByteOffset: i &* 4, as: V.self) }
        @inline(__always) func mask(_ a: V, _ b: V) -> UInt16 {
            let d = a &- b, s = d &>> 15, m = (d ^ s) &- s, n = m.evenHalf | m.oddHalf &<< Int16(truncatingIfNeeded: shift)
            let k = SIMD4<Int16>(1, 2, 4, 8) & ((SIMD4(repeating: 3) &- n) &>> 15)
            return UInt16(truncatingIfNeeded: k.wrappedSum())
        }
        var e = Edges()
        for j in 0..<4 {
            let i = first &+ j &* row, v = load(list &+ i), shift = UInt16(4 &* j)
            var left = V.zero
            if b &+ i > 0 { left = load(b &+ i &- 1) } else { let w = load(b &+ i); for k in 2..<8 { left[k] = w[k &- 2] } }
            e.left |= mask(v, left) &<< shift
            if j > 0 || hasTop { e.top |= mask(v, load(b &+ i &- row)) &<< shift }
        }
        return e
    }
}
