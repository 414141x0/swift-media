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

    /// Smooths brightness, or colour, along 16 pixels.
    /// - Parameters:
    ///   - limits: How much the nearest pixels can change, or -1 where nothing is done.
    ///   - isStrong: Whether the edge is between blocks that were made from what is around them.
    @inline(__always) static func smooth(_ s: inout Sides, _ alpha: Int, _ beta: Int, _ limits: W, _ isStrong: Bool, _ isColor: Bool) {
        let p2 = wide(s[1]), p1 = wide(s[2]), p0 = wide(s[3]), q0 = wide(s[4]), q1 = wide(s[5]), q2 = wide(s[6])
        let a = W(repeating: Int16(alpha)), b = W(repeating: Int16(beta))
        let isEdge = less(distance(p0, q0), a) & less(distance(p1, p0), b) & less(distance(q1, q0), b)
        if isStrong {
            if isColor {
                s[3] = B(truncatingIfNeeded: pick(isEdge, (p1 &+ p1 &+ p0 &+ q1 &+ 2) &>> 2, p0)); s[4] = B(truncatingIfNeeded: pick(isEdge, (q1 &+ q1 &+ q0 &+ p1 &+ 2) &>> 2, q0))
                return
            }
            let p3 = wide(s[0]), q3 = wide(s[7]), isNear = less(distance(p0, q0), (a &>> 2) &+ 2), sum = p0 &+ q0
            let p = isNear & less(distance(p2, p0), b), q = isNear & less(distance(q2, q0), b)
            s[3] = B(truncatingIfNeeded: pick(isEdge, pick(p, (p2 &+ 2 &* p1 &+ 2 &* sum &+ q1 &+ 4) &>> 3, (2 &* p1 &+ p0 &+ q1 &+ 2) &>> 2), p0))
            s[2] = B(truncatingIfNeeded: pick(isEdge & p, (p2 &+ p1 &+ sum &+ 2) &>> 2, p1))
            s[1] = B(truncatingIfNeeded: pick(isEdge & p, (2 &* p3 &+ 3 &* p2 &+ p1 &+ sum &+ 4) &>> 3, p2))
            s[4] = B(truncatingIfNeeded: pick(isEdge, pick(q, (q2 &+ 2 &* q1 &+ 2 &* sum &+ p1 &+ 4) &>> 3, (2 &* q1 &+ q0 &+ p1 &+ 2) &>> 2), q0))
            s[5] = B(truncatingIfNeeded: pick(isEdge & q, (q2 &+ q1 &+ sum &+ 2) &>> 2, q1))
            s[6] = B(truncatingIfNeeded: pick(isEdge & q, (2 &* q3 &+ 3 &* q2 &+ q1 &+ sum &+ 4) &>> 3, q2))
            return
        }
        let isOn = isEdge & ~(limits &>> 15), l = limits & isOn
        if isColor {
            let d = limit((((q0 &- p0) &<< 2) &+ (p1 &- q1) &+ 4) &>> 3, (l &+ 1) & isOn)
            s[3] = narrow(p0 &+ d); s[4] = narrow(q0 &- d)
            return
        }
        let p = less(distance(p2, p0), b) & isOn, q = less(distance(q2, q0), b) & isOn, middle = (p0 &+ q0 &+ 1) &>> 1
        // What is less than a limit is -1, which makes it one larger.
        let d = limit((((q0 &- p0) &<< 2) &+ (p1 &- q1) &+ 4) &>> 3, l &- p &- q)
        s[2] = B(truncatingIfNeeded: p1 &+ (limit((p2 &+ middle &- (p1 &<< 1)) &>> 1, l) & p))
        s[5] = B(truncatingIfNeeded: q1 &+ (limit((q2 &+ middle &- (q1 &<< 1)) &>> 1, l) & q))
        s[3] = narrow(p0 &+ d); s[4] = narrow(q0 &- d)
    }
    /// Smooths an edge of a block.
    static func smooth(_ p: inout [UInt8], _ at: Int, _ stride: Int, isDown: Bool, _ count: Int, _ alpha: Int, _ beta: Int, _ limits: W, _ isStrong: Bool, _ isColor: Bool) {
        var m = p.mutableSpan
        var d = m.mutableBytes, s = Sides(repeating: .zero)
        if isDown {
            loadAcross(d.bytes, at, stride, count, &s)
            smooth(&s, alpha, beta, limits, isStrong, isColor)
            storeAcross(&d, at, stride, count, &s)
            return
        }
        let first = isColor ? 2 : 0
        for k in first..<8 &- first { s[k & 7] = load(d.bytes, at &+ (k &- 4) &* stride) }
        smooth(&s, alpha, beta, limits, isStrong, isColor)
        if isColor { for k in 3..<5 { d.storeBytes(of: s[k & 7].lowHalf, toByteOffset: at &+ (k &- 4) &* stride, as: SIMD8<UInt8>.self) }; return }
        for k in 1..<7 { d.storeBytes(of: s[k & 7], toByteOffset: at &+ (k &- 4) &* stride, as: B.self) }
    }
}

extension H264Blocks {
    /// Smooths all edges of the picture.
    mutating func smooth() {
        guard smoothing.contains(where: { $0.kind != 1 }) else { return }
        for y in 0..<high { for x in 0..<wide { smooth(x, y) } }
    }
    private mutating func smooth(_ x: Int, _ y: Int) {
        let at = y * wide + x
        guard parts[at] >= 0 else { return }
        let how = smoothing[Int(parts[at])]
        if how.kind == 1 { return }
        let p = layout.start + y * 16 * layout.stride + x * 16, c = layout.colorStart + y * 8 * layout.colorStride + x * 8
        let scale = Int(scales[at]), isIntra = kinds[at].isIntra, step = flags[at] & 8 != 0 ? 2 : 1
        // Within one piece without numbers there is nothing to be seen.
        let isEven = !isIntra && numbered[at] == 0 && flags[at] & 16 != 0
        for isDown in [true, false] {
            let other = isDown ? at - 1 : at - wide
            for e in stride(from: 0, to: isEven ? 1 : 4, by: step) {
                var near = scale, strengths = SIMD4<Int32>(repeating: 3), isOutside = false
                if e == 0 {
                    guard isDown ? x > 0 : y > 0, parts[other] >= 0, how.kind != 2 || parts[other] == parts[at] else { continue }
                    near = Int(scales[other]); isOutside = true
                    if isIntra || kinds[other].isIntra { strengths = SIMD4(repeating: 4) }
                }
                if strengths[0] < 4, !isIntra { strengths = steps(x, y, at, isOutside ? other : at, e, isDown); if strengths == .zero { continue } }
                edge(p + (isDown ? e * 4 : e * 4 * layout.stride), isDown, (scale + near + 1) >> 1, how.alpha, how.beta, strengths, 0)
                if e & 1 == 0, film.colorKind > 0 {
                    for k in 0..<2 {
                        let a = Int(H264Tables.colorScale[min(max(scale + how.colors[k], 0), 51)]), b = Int(H264Tables.colorScale[min(max(near + how.colors[k], 0), 51)])
                        edge(c + (isDown ? e * 2 : e * 2 * layout.colorStride), isDown, (a + b + 1) >> 1, how.alpha, how.beta, strengths, k + 1)
                    }
                }
            }
        }
    }
    private mutating func edge(_ at: Int, _ isDown: Bool, _ scale: Int, _ a: Int, _ b: Int, _ strengths: SIMD4<Int32>, _ plane: Int) {
        let i = min(max(scale + a, 0), 51), alpha = Int(H264Tables.alpha[i]), beta = Int(H264Tables.beta[min(max(scale + b, 0), 51)])
        if alpha == 0 || beta == 0 { return }
        var limits = Blocks.W(repeating: -1)
        for k in 0..<4 where strengths[k] > 0 && strengths[k] < 4 {
            let l = Int16(H264Tables.limits[i * 4 + Int(strengths[k])])
            if plane == 0 { for j in 0..<4 { limits[k * 4 + j] = l } } else { limits[k * 2] = l; limits[k * 2 + 1] = l }
        }
        switch plane {
        case 0: Blocks.smooth(&planes.y, at, layout.stride, isDown: isDown, 16, alpha, beta, limits, strengths[0] == 4, false)
        case 1: Blocks.smooth(&planes.u, at, layout.colorStride, isDown: isDown, 8, alpha, beta, limits, strengths[0] == 4, true)
        default: Blocks.smooth(&planes.v, at, layout.colorStride, isDown: isDown, 8, alpha, beta, limits, strengths[0] == 4, true)
        }
    }
    /// How strong each four pixels of an edge are: 2 if there are numbers at a side, 1 if they come from different places.
    private func steps(_ x: Int, _ y: Int, _ at: Int, _ other: Int, _ e: Int, _ isDown: Bool) -> SIMD4<Int32> {
        var s = SIMD4<Int32>.zero
        let row = wide * 4, all = wide * high, a = numbered[at], b = numbered[other]
        for k in 0..<4 {
            let i = isDown ? e : k, j = isDown ? k : e, before = isDown ? e == 0 ? k * 4 + 3 : k * 4 + e - 1 : e == 0 ? 12 + k : (e - 1) * 4 + k
            if a >> UInt16(j * 4 + i) & 1 != 0 || b >> UInt16(before) & 1 != 0 { s[k] = 2; continue }
            let v = (y * 4 + j) * row + x * 4 + i, w = isDown ? v - 1 : v - row
            let p = (y * 2 + j / 2) * wide * 2 + x * 2 + i / 2, q = isDown ? (y * 2 + j / 2) * wide * 2 + (x * 4 + i - 1) / 2 : (y * 4 + j - 1) / 2 * wide * 2 + x * 2 + i / 2
            let a0 = motion.pictures[p], a1 = motion.pictures[p + all * 4], b0 = motion.pictures[q], b1 = motion.pictures[q + all * 4]
            @inline(__always) func isFar(_ m: Int, _ n: Int) -> Bool {
                let d = SIMD2<Int32>(truncatingIfNeeded: motion.vectors[m]) &- SIMD2<Int32>(truncatingIfNeeded: motion.vectors[n])
                return d.x &+ 3 < 0 || d.x > 3 || d.y &+ 3 < 0 || d.y > 3
            }
            let u = all * 16
            if a0 == b0, a1 == b1 {
                var is1 = isFar(v, w) || isFar(v + u, w + u)
                if is1, a0 == a1 { is1 = isFar(v, w + u) || isFar(v + u, w) }
                s[k] = is1 ? 1 : 0
            } else if a0 == b1, a1 == b0 { s[k] = isFar(v, w + u) || isFar(v + u, w) ? 1 : 0 } else { s[k] = 1 }
        }
        return s
    }
}
