// Film/H264Smooth.swift
// Makes the edges between blocks softer where they would be seen, which is done once a picture is complete.

extension Blocks {
    /// Four pixels at each side of an edge, 16 along it: from the farthest at the one side to the farthest at the other.
    typealias Sides = InlineArray<8, SIMD16<UInt8>>

    /// Loads eight pixels across an edge that goes down, for 16 rows.
    @inline(__always) static func loadAcross(_ d: borrowing RawSpan, _ at: Int, _ stride: Int, _ count: Int, _ s: inout Sides) {
        typealias H = SIMD8<UInt8>
        @inline(__always) func pair(_ r: Int) -> B {
            let a = d.load(fromByteOffset: at &- 4 &+ (r < count ? r : 0) &* stride, as: H.self), b = d.load(fromByteOffset: at &- 4 &+ (r &+ 1 < count ? r &+ 1 : 0) &* stride, as: H.self)
            return B(lowHalf: a, highHalf: b)
        }
        for k in 0..<8 { s[k] = pair(k &* 2) }
        thrice(&s)
    }
    /// Every other one of 128 numbers, three times: rows become columns.
    @inline(__always) static func thrice(_ s: inout Sides) {
        @inline(__always) func half(_ x: B, _ y: B) -> (B, B) { (B(lowHalf: x.evenHalf, highHalf: y.evenHalf), B(lowHalf: x.oddHalf, highHalf: y.oddHalf)) }
        let (a0, a1) = half(s[0], s[1]), (b0, b1) = half(s[2], s[3]), (c0, c1) = half(s[4], s[5]), (d0, d1) = half(s[6], s[7])
        let (e0, e2) = half(a0, b0), (e1, e3) = half(a1, b1), (f0, f2) = half(c0, d0), (f1, f3) = half(c1, d1)
        (s[0], s[4]) = half(e0, f0); (s[1], s[5]) = half(e1, f1); (s[2], s[6]) = half(e2, f2); (s[3], s[7]) = half(e3, f3)
    }
    /// Writes them again: columns become rows.
    @inline(__always) static func storeAcross(_ d: inout MutableRawSpan, _ at: Int, _ stride: Int, _ count: Int, _ s: inout Sides) {
        @inline(__always) func mixed(_ x: B, _ y: B) -> (B, B) {
            let a = x.lowHalf, b = y.lowHalf, c = x.highHalf, e = y.highHalf
            return (B(a[0], b[0], a[1], b[1], a[2], b[2], a[3], b[3], a[4], b[4], a[5], b[5], a[6], b[6], a[7], b[7]),
                    B(c[0], e[0], c[1], e[1], c[2], e[2], c[3], e[3], c[4], e[4], c[5], e[5], c[6], e[6], c[7], e[7]))
        }
        // Pairs of 0 and 4, 2 and 6, then of those, then of all.
        let (a0, a1) = mixed(s[0], s[4]), (b0, b1) = mixed(s[2], s[6]), (c0, c1) = mixed(s[1], s[5]), (d0, d1) = mixed(s[3], s[7])
        let (e0, e1) = mixed(a0, b0), (e2, e3) = mixed(a1, b1), (f0, f1) = mixed(c0, d0), (f2, f3) = mixed(c1, d1)
        let (g0, g1) = mixed(e0, f0), (g2, g3) = mixed(e1, f1), (g4, g5) = mixed(e2, f2), (g6, g7) = mixed(e3, f3)
        let all: InlineArray<8, B> = [g0, g1, g2, g3, g4, g5, g6, g7]
        for r in 0..<count { let v = all[(r &>> 1) & 7]; d.storeBytes(of: r & 1 == 0 ? v.lowHalf : v.highHalf, toByteOffset: at &- 4 &+ r &* stride, as: SIMD8<UInt8>.self) }
    }
    @inline(__always) static func distance(_ a: W, _ b: W) -> W { let d = a &- b, s = d &>> 15; return (d ^ s) &- s }
    /// All bits where `a` is less than `b`.
    @inline(__always) static func less(_ a: W, _ b: W) -> W { (a &- b) &>> 15 }
    @inline(__always) static func pick(_ m: W, _ a: W, _ b: W) -> W { a & m | b & ~m }
    @inline(__always) static func limit(_ v: W, _ l: W) -> W { v.clamped(lowerBound: .zero &- l, upperBound: l) }

    /// Smooths brightness, or colour, along 16 pixels. Returns whether anything has to change.
    /// - Parameters:
    ///   - limits: How much the nearest pixels can change, or -1 where nothing is done.
    ///   - isStrong: Whether the edge is between blocks that were made from what is around them.
    @inline(__always) static func smooth(_ s: inout Sides, _ alpha: Int, _ beta: Int, _ limits: W, _ isStrong: Bool, _ isColor: Bool) -> Bool {
        let p2 = wide(s[1]), p1 = wide(s[2]), p0 = wide(s[3]), q0 = wide(s[4]), q1 = wide(s[5]), q2 = wide(s[6])
        let a = W(repeating: Int16(alpha)), b = W(repeating: Int16(beta))
        let isEdge = less(distance(p0, q0), a) & less(distance(p1, p0), b) & less(distance(q1, q0), b)
        if isEdge.min() == 0 { return false }
        if isStrong {
            if isColor {
                s[3] = B(truncatingIfNeeded: pick(isEdge, (p1 &+ p1 &+ p0 &+ q1 &+ 2) &>> 2, p0)); s[4] = B(truncatingIfNeeded: pick(isEdge, (q1 &+ q1 &+ q0 &+ p1 &+ 2) &>> 2, q0))
                return true
            }
            let p3 = wide(s[0]), q3 = wide(s[7]), isNear = less(distance(p0, q0), (a &>> 2) &+ 2), sum = p0 &+ q0
            let p = isNear & less(distance(p2, p0), b), q = isNear & less(distance(q2, q0), b)
            s[3] = B(truncatingIfNeeded: pick(isEdge, pick(p, (p2 &+ 2 &* p1 &+ 2 &* sum &+ q1 &+ 4) &>> 3, (2 &* p1 &+ p0 &+ q1 &+ 2) &>> 2), p0))
            s[2] = B(truncatingIfNeeded: pick(isEdge & p, (p2 &+ p1 &+ sum &+ 2) &>> 2, p1))
            s[1] = B(truncatingIfNeeded: pick(isEdge & p, (2 &* p3 &+ 3 &* p2 &+ p1 &+ sum &+ 4) &>> 3, p2))
            s[4] = B(truncatingIfNeeded: pick(isEdge, pick(q, (q2 &+ 2 &* q1 &+ 2 &* sum &+ p1 &+ 4) &>> 3, (2 &* q1 &+ q0 &+ p1 &+ 2) &>> 2), q0))
            s[5] = B(truncatingIfNeeded: pick(isEdge & q, (q2 &+ q1 &+ sum &+ 2) &>> 2, q1))
            s[6] = B(truncatingIfNeeded: pick(isEdge & q, (2 &* q3 &+ 3 &* q2 &+ q1 &+ sum &+ 4) &>> 3, q2))
            return true
        }
        let isOn = isEdge & ~(limits &>> 15), l = limits & isOn
        if isColor {
            let d = limit((((q0 &- p0) &<< 2) &+ (p1 &- q1) &+ 4) &>> 3, (l &+ 1) & isOn)
            s[3] = narrow(p0 &+ d); s[4] = narrow(q0 &- d)
            return true
        }
        let p = less(distance(p2, p0), b) & isOn, q = less(distance(q2, q0), b) & isOn, middle = (p0 &+ q0 &+ 1) &>> 1
        // What is less than a limit is -1, which makes it one larger.
        let d = limit((((q0 &- p0) &<< 2) &+ (p1 &- q1) &+ 4) &>> 3, l &- p &- q)
        s[2] = B(truncatingIfNeeded: p1 &+ (limit((p2 &+ middle &- (p1 &<< 1)) &>> 1, l) & p))
        s[5] = B(truncatingIfNeeded: q1 &+ (limit((q2 &+ middle &- (q1 &<< 1)) &>> 1, l) & q))
        s[3] = narrow(p0 &+ d); s[4] = narrow(q0 &- d)
        return true
    }
    /// Smooths an edge of a block.
    static func smooth(_ p: inout [UInt8], _ at: Int, _ stride: Int, isDown: Bool, _ count: Int, _ alpha: Int, _ beta: Int, _ limits: W, _ isStrong: Bool, _ isColor: Bool) {
        var m = p.mutableSpan
        var d = m.mutableBytes, s = Sides(repeating: .zero)
        if isDown {
            loadAcross(d.bytes, at, stride, count, &s)
            if smooth(&s, alpha, beta, limits, isStrong, isColor) { storeAcross(&d, at, stride, count, &s) }
            return
        }
        let first = isColor ? 2 : 0
        for k in first..<8 &- first { s[k & 7] = load(d.bytes, at &+ (k &- 4) &* stride) }
        if !smooth(&s, alpha, beta, limits, isStrong, isColor) { return }
        if isColor { for k in 3..<5 { d.storeBytes(of: s[k & 7].lowHalf, toByteOffset: at &+ (k &- 4) &* stride, as: SIMD8<UInt8>.self) }; return }
        for k in 1..<7 { d.storeBytes(of: s[k & 7], toByteOffset: at &+ (k &- 4) &* stride, as: B.self) }
    }
}

extension H264Blocks {
    /// How soft the edges of a block are, for its small blocks from the first on, a bit for each: against what is at the left, and above.
    /// Those with numbers at a side are the softer ones, then those that come from different places.
    private struct Edges { var left: UInt16 = 0, top: UInt16 = 0 }

    /// Smooths all edges of the picture.
    mutating func smooth() {
        guard smoothing.contains(where: { $0.kind != 1 }) else { return }
        for y in 0..<high { for x in 0..<wide { smooth(x, y) } }
    }
    private mutating func smooth(_ x: Int, _ y: Int) {
        let at = y &* wide &+ x
        guard parts[at] >= 0 else { return }
        let how = smoothing[Int(parts[at])]
        if how.kind == 1 { return }
        let p = layout.start &+ y &* 16 &* layout.stride &+ x &* 16, c = layout.colorStart &+ y &* 8 &* layout.colorStride &+ x &* 8
        let scale = Int(scales[at]), isIntra = kinds[at].isIntra, n = numbered[at], step = flags[at] & 8 != 0 ? 2 : 1
        var two = Edges(), one = Edges()
        if !isIntra {
            two.left = n | n &<< 1 & 0xEEEE | (x > 0 ? numbered[at &- 1] &>> 3 & 0x1111 : 0)
            two.top = n | n &<< 4 | (y > 0 ? numbered[at &- wide] &>> 12 : 0)
            one = different(x, y)
        }
        for isDown in [true, false] {
            let other = isDown ? at &- 1 : at &- wide, along = isDown ? 4 : 4 &* layout.stride, colorAlong = isDown ? 4 : 4 &* layout.colorStride
            for e in stride(from: 0, to: 4, by: step) {
                var near = scale, isStrong = false
                if e == 0 {
                    guard isDown ? x > 0 : y > 0, parts[other] >= 0, how.kind != 2 || parts[other] == parts[at] else { continue }
                    near = Int(scales[other]); isStrong = isIntra || kinds[other].isIntra
                }
                var b = 0, a = 0
                if !isIntra, !isStrong {
                    @inline(__always) func bits(_ m: Edges) -> Int {
                        if !isDown { return Int(m.top &>> UInt16(4 &* e)) & 15 }
                        let v = Int(m.left &>> UInt16(e)) & 0x1111
                        return (v | v &>> 3 | v &>> 6 | v &>> 9) & 15
                    }
                    b = bits(two); a = bits(one)
                    if a | b == 0 { continue }
                }
                edge(p &+ e &* along, isDown, (scale &+ near &+ 1) &>> 1, how.alpha, how.beta, b, a, isStrong, 0)
                if e & 1 == 0, film.colorKind > 0 {
                    for k in 0..<2 {
                        let l = Int(H264Tables.colorScale[min(max(scale &+ how.colors[k], 0), 51)]), m = Int(H264Tables.colorScale[min(max(near &+ how.colors[k], 0), 51)])
                        edge(c &+ e / 2 &* colorAlong, isDown, (l &+ m &+ 1) &>> 1, how.alpha, how.beta, b, a, isStrong, k &+ 1)
                    }
                }
            }
        }
    }
    /// - Parameters:
    ///   - two: Which of four parts have numbers at a side, and with `one`, which come from different places. Without any it is an edge
    ///     between pixels that were guessed from others around them.
    @inline(__always) private mutating func edge(_ at: Int, _ isDown: Bool, _ scale: Int, _ a: Int, _ b: Int, _ two: Int, _ one: Int, _ isStrong: Bool, _ plane: Int) {
        typealias W = Blocks.W
        let i = min(max(scale &+ a, 0), 51), alpha = Int(H264Tables.alpha[i]), beta = Int(H264Tables.beta[min(max(scale &+ b, 0), 51)])
        if alpha == 0 || beta == 0 { return }
        func limit(_ k: Int) -> W { W(repeating: Int16(H264Tables.limits[i &* 4 &+ k])) }
        var limits = W(repeating: 0)
        if two | one == 0 { if !isStrong { limits = limit(3) } } else {
            let place = plane == 0 ? W(1, 1, 1, 1, 2, 2, 2, 2, 4, 4, 4, 4, 8, 8, 8, 8) : W(1, 1, 2, 2, 4, 4, 8, 8, 0, 0, 0, 0, 0, 0, 0, 0)
            let isTwo = Blocks.less(.zero, W(repeating: Int16(two)) & place), isOne = Blocks.less(.zero, W(repeating: Int16(one)) & place)
            limits = Blocks.pick(isTwo, limit(2), Blocks.pick(isOne, limit(1), W(repeating: -1)))
        }
        switch plane {
        case 0: Blocks.smooth(&planes.y, at, layout.stride, isDown: isDown, 16, alpha, beta, limits, isStrong, false)
        case 1: Blocks.smooth(&planes.u, at, layout.colorStride, isDown: isDown, 8, alpha, beta, limits, isStrong, true)
        default: Blocks.smooth(&planes.v, at, layout.colorStride, isDown: isDown, 8, alpha, beta, limits, isStrong, true)
        }
    }

    /// Which small blocks of a block come from another picture than those at the left and above, or from farther than a pixel away.
    private func different(_ x: Int, _ y: Int) -> Edges {
        let half = wide &* 2, all = wide &* high &* 4, q = y &* 2 &* half &+ x &* 2, pictures = motion.pictures.span, vectors = motion.vectors.span.bytes
        var isOther = Edges(), isStraight = Edges(), isCrossed = Edges(), isEither = Edges()
        for k in 0..<4 {
            // Quarters against what is at their left and above, and against themselves.
            let i = k & 1, j = k &>> 1, a = q &+ j &* half &+ i, a0 = pictures[a], a1 = pictures[a &+ all]
            let row = UInt16(0x11) &<< UInt16(8 &* j &+ 2 &* i), column = UInt16(3) &<< UInt16(8 &* j &+ 2 &* i)
            if a0 == a1 { isEither.left |= row &<< 1; isEither.top |= column &<< 4 } else { isStraight.left |= row &<< 1; isStraight.top |= column &<< 4 }
            if i > 0 || x > 0 {
                let b0 = pictures[a &- 1], b1 = pictures[a &- 1 &+ all]
                if a0 == b0, a1 == b1 { if a0 == a1 { isEither.left |= row } else { isStraight.left |= row } } else if a0 == b1, a1 == b0 { isCrossed.left |= row } else { isOther.left |= row }
            }
            if j > 0 || y > 0 {
                let b0 = pictures[a &- half], b1 = pictures[a &- half &+ all]
                if a0 == b0, a1 == b1 { if a0 == a1 { isEither.top |= column } else { isStraight.top |= column } } else if a0 == b1, a1 == b0 { isCrossed.top |= column } else { isOther.top |= column }
            }
        }
        let same = far(vectors, x, y, 0), first = far(vectors, x, y, all &* 4)
        var e = Edges(left: isOther.left | isStraight.left & (same.left | first.left), top: isOther.top | isStraight.top & (same.top | first.top))
        if isCrossed.left | isCrossed.top | isEither.left | isEither.top != 0 {
            let u = far(vectors, x, y, 0, against: all &* 4), v = far(vectors, x, y, all &* 4, against: 0), l = u.left | v.left, t = u.top | v.top
            e.left |= isCrossed.left & l | isEither.left & l & (same.left | first.left)
            e.top |= isCrossed.top & t | isEither.top & t & (same.top | first.top)
        }
        return e
    }
    /// Which small blocks have moved more than a pixel away from their neighbours, in the list that begins at `list`.
    @inline(__always) private func far(_ d: borrowing RawSpan, _ x: Int, _ y: Int, _ list: Int, against other: Int? = nil) -> Edges {
        typealias V = SIMD8<Int16>
        let row = wide &* 4, first = y &* 4 &* row &+ x &* 4, b = other ?? list
        @inline(__always) func load(_ i: Int) -> V { d.load(fromByteOffset: i &* 4, as: V.self) }
        @inline(__always) func mask(_ a: V, _ b: V) -> UInt16 {
            let d = a &- b, s = d &>> 15, m = (d ^ s) &- s, n = m.evenHalf | m.oddHalf
            let k = SIMD4<Int16>(1, 2, 4, 8) & ((SIMD4(repeating: 3) &- n) &>> 15)
            return UInt16(truncatingIfNeeded: k.wrappedSum())
        }
        var e = Edges()
        for j in 0..<4 {
            let i = first &+ j &* row, v = load(list &+ i), shift = UInt16(4 &* j)
            var left = V.zero
            if b &+ i > 0 { left = load(b &+ i &- 1) } else { let w = load(b &+ i); for k in 2..<8 { left[k] = w[k &- 2] } }
            e.left |= mask(v, left) &<< shift
            if j > 0 || y > 0 { e.top |= mask(v, load(b &+ i &- row)) &<< shift }
        }
        return e
    }
}
