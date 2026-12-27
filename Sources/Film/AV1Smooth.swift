// Film/AV1Smooth.swift
// What happens to an AV1 picture once its blocks are there: softer edges, less noise along them, more width, and repairs.

import SIMDKit

/// How much an edge is softened.
struct AV1Softness: Sendable {
    /// How different pixels next to each other can be on one side, how large the step is at the edge, and what is a step at all. All are too small
    /// for anything where nothing is to be done.
    var limit: Int16 = -1, edge: Int16 = -1, step: Int16 = 0
    init(level: Int, sharpness: Int, bits: Int) {
        if level == 0 { return }
        var l = level >> (sharpness > 4 ? 2 : sharpness > 0 ? 1 : 0)
        if sharpness > 0 { l = min(l, 9 - sharpness) }
        l = max(l, 1)
        limit = Int16(l << (bits - 8)); edge = Int16((2 * (level + 2) + l) << (bits - 8)); step = Int16((level >> 4) << (bits - 8))
    }
}

/// Which of the arrays a picture has a step is made from, or ends in.
enum AV1Stage { case pixels, cleaned, wide, cleanedWide, repaired }

extension AV1Blocks {
    mutating func beginSmoothing(_ l: AV1Look) {
        let cleans = l.cleans && (0..<1 << l.cleanBits).contains { l.cleaning[$0] != .zero }, isWide = l.stretch != 8, repairs = l.repairs != .zero, n = pixels.count
        if cleans, cleaned.isEmpty { cleaned = [UInt16](repeating: 0, count: n) }
        if isWide, wide.isEmpty { wide = [UInt16](repeating: 0, count: n) }
        if isWide, cleans, cleanedWide.isEmpty { cleanedWide = [UInt16](repeating: 0, count: n) }
        if repairs, repaired.isEmpty { repaired = [UInt16](repeating: 0, count: n) }
        beforeRepairs = isWide ? cleans ? .cleanedWide : .wide : cleans ? .cleaned : .pixels
        last = repairs ? .repaired : beforeRepairs
        softens = l.strengths.x > 0 || l.strengths.y > 0
        softness = softens ? (0..<64).map { AV1Softness(level: $0, sharpness: l.sharpness, bits: bits) } : []
        // A picture without colours has the same everywhere.
        if !isGray { return }
        let v = UInt16(1 << (bits - 1)), r = begins[1]..<pixels.count
        switch last { case .pixels: break; case .cleaned: for i in r { cleaned[i] = v }; case .wide: for i in r { wide[i] = v }; case .cleanedWide: for i in r { cleanedWide[i] = v }; case .repaired: for i in r { repaired[i] = v } }
    }
    /// Does all of that for as many rows as can be done after another row of the largest blocks.
    mutating func finish(_ j: AV1Job, _ r: borrowing AV1Reader) {
        let l = j.look, size = 4 << log, isLast = (row + 1) << log >= down, planes = isGray ? 1 : 3
        if softens { for p in 0..<planes where p == 0 || l.strengths[p + 1] > 0 { soften(l, r, p) } }
        // The next row still changes some pixels of this one.
        let first = max(row * size - 8, 0), end = isLast ? down * 4 : (row + 1) * size - 8
        let cleans = beforeRepairs == .cleaned || beforeRepairs == .cleanedWide, isWide = beforeRepairs == .wide || beforeRepairs == .cleanedWide
        if cleans { clean(l, r, first, end) }
        for p in 0..<planes {
            let half = p > 0 ? 1 : 0, w = (l.width + half) >> half, to = (layout.width + half) >> half, h = (layout.height + half) >> half, a = first >> half, b = min(end >> half, h)
            if isWide {
                // For repairs, two more rows are needed.
                stretch(p, from: .pixels, to: .wide, w, to, first == 0 ? 0 : a + 2, isLast ? b : b + 2)
                if cleans { stretch(p, from: .cleaned, to: .cleanedWide, w, to, a, b) }
            }
            if last != .repaired { continue }
            var y = a
            while y < b {
                let bottom = min((y + 8 >> half) / (64 >> half) * (64 >> half) + 56 >> half, b)
                repair(l, r, p, y, bottom, to, h)
                y = bottom
            }
        }
    }

    // MARK: - Softer edges

    /// Softens the edges of a row of the largest blocks in one plane: first all that stand, then those that lie.
    private mutating func soften(_ l: AV1Look, _ r: borrowing AV1Reader, _ p: Int) {
        let half = p > 0 ? 1 : 0, first = row << log, end = min(first + 1 << log, (l.height + 3) >> 2), stride = strides[p], start = starts[p], bits = bits
        let map = r.map.span, blocks = r.blocks.span, sizes = r.sizes.span, soft = softness.span, columns = (l.width + 4 << half - 1) >> (2 + half)
        /// Of the block that has some pixels: how large its transforms are there, and how much it is softened.
        @inline(__always) func look(_ x: Int, _ y: Int, _ isLying: Bool) -> (size: Int, level: Int, block: Int) {
            let at = (y &<< half | half) &* across &+ (x &<< half | half), k = Int(map[at]), level = Int(blocks[k].strengths[p > 0 ? p &+ 1 : isLying ? 1 : 0])
            if p > 0 { let l = blocks[k].logs, s = blocks[k].isLossless ? 0 : min(max(Int(isLying ? l.y : l.x) &- 1, 0), 3); return (s, level, k) }
            let t = Int(sizes[at])
            return (isLying ? t &>> 3 : t & 7, level, k)
        }
        var s = pixels.mutableSpan, d = s.mutableBytes
        for isLying in [false, true] as InlineArray<2, Bool> {
            /// Along the edge and away from it, in units of 4 pixels.
            let rows = first >> half..<(end + half) >> half
            /// How an edge before a unit is softened: how many pixels change, and how much.
            @inline(__always) func edge(_ x: Int, _ y: Int) -> (width: Int, level: Int) {
                let here = look(x, y, isLying), at = isLying ? y : x
                if at & ((1 &<< here.size) &- 1) != 0 { return (0, 0) }
                let before = isLying ? look(x, y &- 1, true) : look(x &- 1, y, false), k = blocks[here.block]
                // Inside of a block without any differences there are no edges.
                if before.block == here.block, k.isEmpty, k.isMoved { return (0, 0) }
                let level = here.level > 0 ? here.level : before.level
                return level == 0 ? (0, 0) : (min(here.size, before.size), level)
            }
            for y in Swift.stride(from: rows.lowerBound, to: rows.upperBound, by: isLying ? 1 : 2) {
                if isLying, y == 0 { continue }
                for x in Swift.stride(from: isLying ? 0 : 1, to: columns, by: isLying ? 2 : 1) {
                    // Two at once.
                    let a = edge(x, y), isMore = isLying ? x &+ 1 < columns : y &+ 1 < rows.upperBound, b = isMore ? edge(isLying ? x &+ 1 : x, isLying ? y : y &+ 1) : (width: 0, level: 0)
                    if a.level | b.level == 0 { continue }
                    let at = start &+ (y &* stride &+ x) &* 4, m = min(max(a.level > 0 ? a.width : 0, b.level > 0 ? b.width : 0), p > 0 ? 1 : 2)
                    AV1Edges.soften(&d, at, stride, isLying: isLying, isColor: p > 0, m, (a.width, soft[a.level]), (b.width, soft[b.level]), bits)
                }
            }
        }
    }

    // MARK: - Less noise

    /// Cleans some rows, eight by eight pixels at a time, along the edges that are there.
    private mutating func clean(_ l: AV1Look, _ r: borrowing AV1Reader, _ first: Int, _ end: Int) {
        let shift = bits - 8, planes = isGray ? 1 : 3
        for p in 0..<planes {
            let half = p > 0 ? 1 : 0, w = across * 4 >> half, stride = strides[p], bottom = down * 4 >> half
            // What isn't in the picture is far too bright to count.
            let none = UInt16(AV1Cleaning.none)
            for y in max((first >> half) - 2, 0)..<min((end >> half) + 2, bottom) { let at = starts[p] + y * stride; for i in 1...4 { pixels[at &- i] = none; pixels[at &+ w &+ i &- 1] = none } }
            if first == 0 { for i in starts[p] - 2 * stride - 4..<starts[p] - 2 * stride + w + 4 { pixels[i] = none; pixels[i + stride] = none } }
            if end >= down * 4 { for i in starts[p] + bottom * stride - 4..<starts[p] + bottom * stride + w + 4 { pixels[i] = none; pixels[i + stride] = none } }
            for y in first >> half..<end >> half {
                let at = starts[p] &+ y &* stride
                var s = cleaned.mutableSpan, d = s.mutableBytes, x = 0
                let from = pixels.span.bytes
                while x < w { AV1Pixels.store(AV1Pixels.load(from, at &+ x), &d, at &+ x); x &+= 8 }
            }
        }
        let map = r.map.span, blocks = r.blocks.span, cleaning = r.cleaning.span, from = pixels.span.bytes
        var s = cleaned.mutableSpan, d = s.mutableBytes
        for y in stride(from: first >> 2, to: end >> 2, by: 2) {
            for x in stride(from: 0, to: across, by: 2) {
                let i = Int(cleaning[(y &>> 4) &* r.cleaningStride &+ x &>> 4])
                if i < 0 { continue }
                let at = y &* across &+ x
                if blocks[Int(map[at])].isEmpty, blocks[Int(map[at &+ 1])].isEmpty, blocks[Int(map[at &+ across])].isEmpty, blocks[Int(map[at &+ across &+ 1])].isEmpty { continue }
                let c = l.cleaning[i]
                if c == .zero { continue }
                let here = starts[0] &+ (y &* strides[0] &+ x) &* 4
                let (way, contrast) = c.x > 0 || c.z > 0 ? AV1Cleaning.direction(from, here, strides[0], shift) : (0, 0)
                if c.x > 0 || c.y > 0 {
                    // Where there is little contrast, less is done along the edge.
                    let more = contrast >> 6 > 0 ? min(63 - (contrast >> 6).leadingZeroBitCount, 12) : 0, main = contrast > 0 ? (Int(c.x) << shift * (4 + more) + 8) >> 4 : 0
                    AV1Cleaning.clean(from, &d, here, strides[0], isColor: false, main, Int(c.y) << shift, l.damping + shift, c.x > 0 ? way : 0, shift)
                }
                if !isGray, c.z > 0 || c.w > 0 {
                    for p in 1..<3 { AV1Cleaning.clean(from, &d, starts[p] &+ (y &* strides[p] &+ x) &* 2, strides[p], isColor: true, Int(c.z) << shift, Int(c.w) << shift, l.damping + shift - 1, c.z > 0 ? way : 0, shift) }
                }
            }
        }
    }

    // MARK: - More width

    private mutating func stretch(_ p: Int, from: AV1Stage, to: AV1Stage, _ w: Int, _ wide: Int, _ first: Int, _ end: Int) {
        let step = (w << 14 + wide / 2) / wide, off = wide * step - w << 14, begin = ((-((wide - w) << 13) + wide / 2) / wide + 128 - off / 2) & 16383, last = across * 4 >> (p > 0 ? 1 : 0) - 1, most = 1 << bits - 1, all = AV1Tables.stretches, taps = all.span
        for y in first..<end {
            let at = starts[p] + y * strides[p]
            for x in 0..<wide {
                let q = begin &+ x &* step &- 16384, t = taps[(q & 16383) &>> 8], i = q &>> 14
                var sum = 64
                for k in 0..<8 { let c = at &+ min(max(i &+ k &- 3, 0), last); sum &+= Int(t[k]) &* Int(from == .pixels ? pixels[c] : cleaned[c]) }
                let v = UInt16(truncatingIfNeeded: min(max(sum &>> 7, 0), most))
                if to == .wide { self.wide[at &+ x] = v } else { cleanedWide[at &+ x] = v }
            }
        }
    }

    // MARK: - Repairs

    /// Repairs some rows of a plane that belong together. Rows around them are only taken as they were before they were cleaned.
    private mutating func repair(_ l: AV1Look, _ r: borrowing AV1Reader, _ p: Int, _ y: Int, _ end: Int, _ w: Int, _ h: Int) {
        let half = p > 0 ? 1 : 0, stride = strides[p], start = starts[p], line = AV1Repairs.line(w), top = (y + 8 >> half) / (64 >> half) * (64 >> half) - 8 >> half, bottom = top + 64 >> half
        if stripe.count < line * 70 { stripe = [UInt16](repeating: 0, count: line * 70 + 16) }
        let isRaw = beforeRepairs == .wide || beforeRepairs == .cleanedWide
        for i in y - 3..<end + 3 {
            var k = min(max(i, 0), h - 1), isInside = true
            if k < top { k = max(top - 2, k); isInside = false } else if k >= bottom { k = min(bottom + 1, k); isInside = false }
            let from = start + k * stride, to = (i - y + 3) * line + 16
            func copy(_ a: [UInt16]) {
                let s = a.span.bytes
                var m = stripe.mutableSpan, d = m.mutableBytes, x = 0
                while x < w { AV1Pixels.store(AV1Pixels.load(s, from &+ x), &d, to &+ x); x &+= 8 }
            }
            switch isInside ? beforeRepairs : isRaw ? .wide : .pixels { case .cleaned: copy(cleaned); case .wide: copy(wide); case .cleanedWide: copy(cleanedWide); default: copy(pixels) }
            for x in 1...3 { stripe[to - x] = stripe[to]; stripe[to + w - 1 + x] = stripe[to + w - 1] }
        }
        let n = r.repairCounts[p], size = l.repairs[p] == 0 ? 1 << 30 : 1 << (p > 0 ? l.repairSizes.y : l.repairSizes.x)
        var x = 0
        while x < w {
            let c = x / size, right = l.repairs[p] == 0 || c >= n.x - 1 ? w : x + size, u = l.repairs[p] == 0 ? AV1Repair() : r.repairs[n.z + min((y + 8 >> half) / size, n.y - 1) * n.x + min(c, n.x - 1)]
            var s = repaired.mutableSpan, d = s.mutableBytes
            let from = 3 * line + 16 + x, to = start + y * stride + x
            switch u.kind {
            case 1: AV1Repairs.sharpen(stripe.span.bytes, from, line, u.factors, right - x, end - y, bits, &d, to, stride)
            case 2: AV1Repairs.guide(stripe.span.bytes, from, line, AV1Tables.guides[Int(u.set)], u.factors, right - x, end - y, bits, &d, to, stride, &sums)
            default:
                let f = stripe.span.bytes
                for r in 0..<end - y { var c = 0; while c < right - x { AV1Pixels.store(AV1Pixels.load(f, from &+ r &* line &+ c), &d, to &+ r &* stride &+ c); c &+= 8 } }
            }
            x = right
        }
    }
}

/// Softer edges.
enum AV1Edges {
    typealias S = SIMD8<Int16>
    typealias Eight = VP9Pixels.Eight
    @inline(__always) private static func isAny(_ m: S) -> Bool { let a = m.lowHalf | m.highHalf, b = a.lowHalf | a.highHalf; return b[0] | b[1] != 0 }
    /// Everything set where a number is larger than another.
    @inline(__always) private static func over(_ a: S, _ b: S) -> S { (b &- a) &>> 15 }
    @inline(__always) private static func both(_ a: Int16, _ b: Int16) -> S { S(a, a, a, a, b, b, b, b) }

    /// Softens an edge of eight pixels, of which each half can have another strength.
    /// - Parameters:
    ///   - most: The larger of both widths: 0 changes two pixels on each side, 1 up to three, and 2 up to six.
    static func soften(_ d: inout MutableRawSpan, _ at: Int, _ stride: Int, isLying: Bool, isColor: Bool, _ most: Int, _ a: (Int, AV1Softness), _ b: (Int, AV1Softness), _ bits: Int) {
        var v = isLying ? Eight(d.bytes, at &- 4 &* stride, stride) : Eight(d.bytes, at &- 4, stride)
        if !isLying { v.turn() }
        let limit = both(a.1.limit, b.1.limit), edge = both(a.1.edge, b.1.edge), step = both(a.1.step, b.1.step), isWider = both(a.0 > 0 ? -1 : 0, b.0 > 0 ? -1 : 0)
        let p3 = v.a, p2 = v.b, p1 = v.c, p0 = v.d, q0 = v.e, q1 = v.f, q2 = v.g, q3 = v.h, dp = (p1 &- p0).size, dq = (q1 &- q0).size, one = S(repeating: 1 &<< Int16(bits &- 8))
        var m = over(dp, limit) | over(dq, limit) | over((p0 &- q0).size &* 2 &+ (p1 &- q1).size &>> 1, edge), flat = S.zero
        if most > 0 {
            var n = over((p2 &- p1).size, limit) | over((q2 &- q1).size, limit)
            if !isColor { n |= over((p3 &- p2).size, limit) | over((q3 &- q2).size, limit) }
            m |= n & isWider
        }
        m = ~m
        if !isAny(m) { return }
        if most > 0 {
            var n = over(dp, one) | over(dq, one) | over((p2 &- p0).size, one) | over((q2 &- q0).size, one)
            if !isColor { n |= over((p3 &- p0).size, one) | over((q3 &- q0).size, one) }
            flat = m & isWider & ~n
        }
        if isAny(m & ~flat) {
            let middle = 128 &* one[0], high = 2 &* middle &- 1
            @inline(__always) func limited(_ a: S) -> S { a.limited(0 &- middle, middle &- 1) }
            let isStep = over(dp, step) | over(dq, step), f = limited((limited(p1 &- q1) & isStep) &+ (q0 &- p0) &* 3) & m & ~flat
            let x = limited(f &+ 4) &>> 3, y = limited(f &+ 3) &>> 3, z = ((x &+ 1) &>> 1) & ~isStep
            v.d = VP9Pixels.within(p0 &+ y, high); v.e = VP9Pixels.within(q0 &- x, high); v.c = VP9Pixels.within(p1 &+ z, high); v.f = VP9Pixels.within(q1 &- z, high)
        }
        if most > 0, isAny(flat) {
            @inline(__always) func put(_ o: inout S, _ n: S) { o = o & ~flat | n & flat }
            if isColor {
                put(&v.c, (p2 &* 3 &+ p1 &* 2 &+ p0 &* 2 &+ q0 &+ 4) &>> 3); put(&v.d, (p2 &+ p1 &* 2 &+ p0 &* 2 &+ q0 &* 2 &+ q1 &+ 4) &>> 3)
                put(&v.e, (p1 &+ p0 &* 2 &+ q0 &* 2 &+ q1 &* 2 &+ q2 &+ 4) &>> 3); put(&v.f, (p0 &+ q0 &* 2 &+ q1 &* 2 &+ q2 &* 3 &+ 4) &>> 3)
            } else {
                var t = p3 &* 3 &+ p2 &* 2 &+ p1 &+ p0 &+ q0 &+ 4
                put(&v.b, t &>> 3); t = t &+ p1 &- p2 &+ q1 &- p3
                put(&v.c, t &>> 3); t = t &+ p0 &- p1 &+ q2 &- p3
                put(&v.d, t &>> 3); t = t &+ q0 &- p0 &+ q3 &- p3
                put(&v.e, t &>> 3); t = t &+ q1 &- q0 &+ q3 &- p2
                put(&v.f, t &>> 3); t = t &+ q2 &- q1 &+ q3 &- p1
                put(&v.g, t &>> 3)
                if most > 1 {
                    let isWidest = flat & both(a.0 > 1 ? -1 : 0, b.0 > 1 ? -1 : 0)
                    if isAny(isWidest), softenWidely(&d, at, stride, isLying: isLying, v, isWidest, one) { return }
                }
            }
        }
        if isLying {
            VP9Pixels.store(v.c, &d, at &- 2 &* stride); VP9Pixels.store(v.d, &d, at &- stride); VP9Pixels.store(v.e, &d, at); VP9Pixels.store(v.f, &d, at &+ stride)
            if most > 0, !isColor { VP9Pixels.store(v.b, &d, at &- 3 &* stride); VP9Pixels.store(v.g, &d, at &+ 2 &* stride) }
        } else { v.turn(); v.store(&d, at &- 4, stride) }
    }
    /// The widest filter, where seven pixels on each side are flat.
    /// - Parameter o: What the other filters made of the four on each side that are nearest to the edge.
    /// - Returns: Whether it is used at all. Then everything is written.
    @inline(__always) private static func softenWidely(_ d: inout MutableRawSpan, _ at: Int, _ stride: Int, isLying: Bool, _ o: Eight, _ flat: S, _ one: S) -> Bool {
        var p = isLying ? Eight(d.bytes, at &- 8 &* stride, stride) : Eight(d.bytes, at &- 8, stride), q = isLying ? Eight(d.bytes, at, stride) : Eight(d.bytes, at, stride)
        if !isLying { p.turn(); q.turn() }
        let p6 = p.b, p5 = p.c, p4 = p.d, p3 = p.e, p2 = p.f, p1 = p.g, p0 = p.h, q0 = q.a, q1 = q.b, q2 = q.c, q3 = q.d, q4 = q.e, q5 = q.f, q6 = q.g
        let m = flat & ~(over((p4 &- p0).size, one) | over((p5 &- p0).size, one) | over((p6 &- p0).size, one) | over((q4 &- q0).size, one) | over((q5 &- q0).size, one) | over((q6 &- q0).size, one))
        if !isAny(m) { return false }
        p.f = o.b; p.g = o.c; p.h = o.d; q.a = o.e; q.b = o.f; q.c = o.g
        // With twelve bits, a sum needs all 16.
        @inline(__always) func put(_ o: inout S, _ n: S) { o = o & ~m | (n &>> 4 & 0x0FFF) & m }
        var t = p6 &* 7 &+ p5 &* 2 &+ p4 &* 2 &+ p3
        t = t &+ p2 &+ p1 &+ p0 &+ q0 &+ 8
        // Those next to the middle count twice.
        put(&p.c, t); t = t &+ q1 &- p6 &+ p3 &- p6
        put(&p.d, t); t = t &+ q2 &- p6 &+ p2 &- p5
        put(&p.e, t); t = t &+ q3 &- p6 &+ p1 &- p4
        put(&p.f, t); t = t &+ q4 &- p6 &+ p0 &- p3
        put(&p.g, t); t = t &+ q5 &- p6 &+ q0 &- p2
        put(&p.h, t); t = t &+ q6 &- p6 &+ q1 &- p1
        put(&q.a, t); t = t &+ q6 &- p5 &+ q2 &- p0
        put(&q.b, t); t = t &+ q6 &- p4 &+ q3 &- q0
        put(&q.c, t); t = t &+ q6 &- p3 &+ q4 &- q1
        put(&q.d, t); t = t &+ q6 &- p2 &+ q5 &- q2
        put(&q.e, t); t = t &+ q6 &- p1 &+ q6 &- q3
        put(&q.f, t)
        if isLying { p.store(&d, at &- 8 &* stride, stride); q.store(&d, at, stride) } else { p.turn(); q.turn(); p.store(&d, at &- 8, stride); q.store(&d, at, stride) }
        return true
    }
}

/// Less noise around edges, without making those softer.
enum AV1Cleaning {
    typealias S = SIMD8<Int16>
    typealias I = SIMD8<Int32>
    /// What stands where there are no pixels.
    static let none: Int16 = 30000

    /// In which of eight directions eight by eight pixels are most alike, and how much more so than across.
    static func direction(_ d: RawSpan, _ at: Int, _ stride: Int, _ shift: Int) -> (Int, Int) {
        var v = VP9Pixels.Eight(d, at, stride)
        let s = Int16(truncatingIfNeeded: shift)
        v.a = v.a &>> s &- 128; v.b = v.b &>> s &- 128; v.c = v.c &>> s &- 128; v.d = v.d &>> s &- 128; v.e = v.e &>> s &- 128; v.f = v.f &>> s &- 128; v.g = v.g &>> s &- 128; v.h = v.h &>> s &- 128
        var costs = InlineArray<8, Int32>(repeating: 0)
        /// The squares of all sums, with their weights.
        @inline(__always) func cost(_ a: S, _ w: I) -> Int32 { let x = I(a), y = x &* x &* w, z = y.lowHalf &+ y.highHalf, u = z.lowHalf &+ z.highHalf; return u[0] &+ u[1] }
        /// Straight down, and by half a pixel to each side.
        @inline(__always) func three(_ v: VP9Pixels.Eight) -> (Int32, Int32, Int32) {
            let a = v.a &+ v.b, b = v.c &+ v.d, c = v.e &+ v.f, e = v.g &+ v.h
            @inline(__always) func sums(_ r0: S, _ r1: S, _ r2: S, _ r3: S) -> Int32 {
                // Each pair of rows is one to the right of the one before.
                let low = r0 &+ S(0, r1[0], r1[1], r1[2], r1[3], r1[4], r1[5], r1[6]) &+ S(0, 0, r2[0], r2[1], r2[2], r2[3], r2[4], r2[5]) &+ S(0, 0, 0, r3[0], r3[1], r3[2], r3[3], r3[4])
                let high = S(r1[7], r2[7], r3[7], 0, 0, 0, 0, 0) &+ S(r2[6], r3[6], 0, 0, 0, 0, 0, 0) &+ S(r3[5], 0, 0, 0, 0, 0, 0, 0)
                return cost(low, I(420, 210, 140, 105, 105, 105, 105, 105)) &+ cost(high, I(140, 210, 420, 0, 0, 0, 0, 0))
            }
            return (cost(a &+ b &+ c &+ e, I(repeating: 105)), sums(a, b, c, e), sums(e, c, b, a))
        }
        (costs[6], costs[7], costs[5]) = three(v)
        let rows = v
        v.turn()
        (costs[2], costs[1], costs[3]) = three(v)
        @inline(__always) func slant(_ a: S, _ b: S, _ c: S, _ e: S, _ f: S, _ g: S, _ h: S, _ k: S) -> Int32 {
            // Each row is one to the right of the one before.
            var low = a &+ S(0, b[0], b[1], b[2], b[3], b[4], b[5], b[6]) &+ S(0, 0, c[0], c[1], c[2], c[3], c[4], c[5]) &+ S(0, 0, 0, e[0], e[1], e[2], e[3], e[4])
            low = low &+ S(0, 0, 0, 0, f[0], f[1], f[2], f[3]) &+ S(0, 0, 0, 0, 0, g[0], g[1], g[2]) &+ S(0, 0, 0, 0, 0, 0, h[0], h[1]) &+ S(0, 0, 0, 0, 0, 0, 0, k[0])
            var high = S(b[7], c[7], e[7], f[7], g[7], h[7], k[7], 0) &+ S(c[6], e[6], f[6], g[6], h[6], k[6], 0, 0) &+ S(e[5], f[5], g[5], h[5], k[5], 0, 0, 0) &+ S(f[4], g[4], h[4], k[4], 0, 0, 0, 0)
            high = high &+ S(g[3], h[3], k[3], 0, 0, 0, 0, 0) &+ S(h[2], k[2], 0, 0, 0, 0, 0, 0) &+ S(k[1], 0, 0, 0, 0, 0, 0, 0)
            return cost(low, I(840, 420, 280, 210, 168, 140, 120, 105)) &+ cost(high, I(120, 140, 168, 210, 280, 420, 840, 0))
        }
        costs[0] = slant(rows.a, rows.b, rows.c, rows.d, rows.e, rows.f, rows.g, rows.h)
        costs[4] = slant(rows.h, rows.g, rows.f, rows.e, rows.d, rows.c, rows.b, rows.a)
        var best = 0
        for i in 1..<8 where costs[i] > costs[best] { best = i }
        return (best, Int(costs[best] &- costs[(best &+ 4) & 7]) >> 10)
    }

    /// Cleans eight by eight pixels of brightness, or four by four of a colour.
    /// - Parameters:
    ///   - main: How strongly along the edge, and `side` in the directions beside that.
    ///   - reach: How different pixels can be and still count.
    static func clean(_ s: RawSpan, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int, isColor: Bool, _ main: Int, _ side: Int, _ reach: Int, _ way: Int, _ shift: Int) {
        switch (main > 0, side > 0) {
        case (true, true): make(s, &d, at, stride, isColor, main, side, reach, way, shift, true, true)
        case (true, false): make(s, &d, at, stride, isColor, main, side, reach, way, shift, true, false)
        case (false, true): make(s, &d, at, stride, isColor, main, side, reach, way, shift, false, true)
        default: break
        }
    }
    /// Rows of a block and two around it. They are taken once, and then everything comes from here, where nothing has to be checked.
    private typealias Rows = InlineArray<16, SIMD16<Int16>>
    @inline(__always) private static func make(_ s: RawSpan, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int, _ isColor: Bool, _ main: Int, _ side: Int, _ reach: Int, _ way: Int, _ shift: Int, _ hasMain: Bool, _ hasSide: Bool) {
        var rows = Rows(repeating: .zero)
        // Both sides have some more pixels: four, or two for a colour, where two rows are next to each other.
        for r in 0..<(isColor ? 8 : 12) {
            let i = at &+ (r &- 2) &* stride
            if isColor { let v = VP9Pixels.load(s, i &- 2); rows[r].lowHalf = v; if r > 0 { rows[r &- 1].highHalf = v } } else { rows[r] = s.load(fromByteOffset: (i &- 4) &* 2, as: SIMD16<Int16>.self) }
        }
        let middle = isColor ? SIMD16<UInt8>(4, 5, 6, 7, 8, 9, 10, 11, 20, 21, 22, 23, 24, 25, 26, 27) : SIMD16<UInt8>(8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23)
        /// How many rows down, and which bytes of them.
        typealias Way = (down: Int, bytes: SIMD16<UInt8>)
        /// The next two pixels in a direction, and the two on the other side.
        @inline(__always) func ways(_ w: Int) -> (Way, Way, Way, Way) {
            let down = SIMD8<Int8>(-1, 0, 0, 0, 1, 1, 1, 1), right = SIMD8<Int8>(1, 1, 1, 1, 1, 0, 0, 0), farDown = SIMD8<Int8>(-2, -1, 0, 1, 2, 2, 2, 2), farRight = SIMD8<Int8>(2, 2, 2, 2, 2, 1, 0, -1), k = w & 7
            @inline(__always) func one(_ y: Int8, _ x: Int8) -> Way { (Int(y) &+ 2, middle &+ SIMD16(repeating: UInt8(truncatingIfNeeded: x &* 2))) }
            return (one(down[k], right[k]), one(0 &- down[k], 0 &- right[k]), one(farDown[k], farRight[k]), one(0 &- farDown[k], 0 &- farRight[k]))
        }
        @inline(__always) func pick(_ r: Int, _ w: Way) -> S {
            rows[(r &+ w.down) & 15].lanes(atBytes: w.bytes)
        }
        @inline(__always) func log(_ v: Int) -> Int { 63 &- max(v, 1).leadingZeroBitCount }
        let along = ways(way), left = ways(way &+ 6), right = ways(way &+ 2)
        let limit = S(repeating: Int16(truncatingIfNeeded: main)), fall = S(repeating: Int16(truncatingIfNeeded: min(log(main) &- reach, 0))), isOdd = main &>> shift & 1 == 1, w0: Int16 = isOdd ? 3 : 4, w1: Int16 = isOdd ? 3 : 2
        let sideLimit = S(repeating: Int16(truncatingIfNeeded: side)), sideFall = S(repeating: Int16(truncatingIfNeeded: min(log(side) &- reach, 0)))
        /// How much a pixel counts: less if it is very different, since then it belongs to something else.
        @inline(__always) func part(_ p: S, _ x: S, _ limit: S, _ down: S) -> S {
            // The limit less what falls away, with the sign of the difference.
            let v = p &- x, a = p.distance(to: x), n = a.lesser((limit &- a.shifted(by: down)).greater(.zero)), sign = v &>> 15
            return (n ^ sign) &- sign
        }
        /// Those that aren't there are the largest, and become the smallest.
        @inline(__always) func there(_ a: S) -> S { a & (a &- none) &>> 15 }
        var r = 0, i = at
        while r < (isColor ? 4 : 8) {
            let x = pick(r, (2, middle))
            var sum = S.zero, most = x, least = x
            if hasMain {
                let a = pick(r, along.0), b = pick(r, along.1), c = pick(r, along.2), e = pick(r, along.3)
                sum = (part(a, x, limit, fall) &+ part(b, x, limit, fall)) &* w0 &+ (part(c, x, limit, fall) &+ part(e, x, limit, fall)) &* w1
                if hasSide { least = least.lesser(a).lesser(b).lesser(c.lesser(e)); most = most.greater(there(a)).greater(there(b)).greater(there(c).greater(there(e))) }
            }
            if hasSide {
                let a = pick(r, left.0), b = pick(r, left.1), c = pick(r, right.0), e = pick(r, right.1)
                let f = pick(r, left.2), g = pick(r, left.3), h = pick(r, right.2), k = pick(r, right.3)
                let near = part(a, x, sideLimit, sideFall) &+ part(b, x, sideLimit, sideFall) &+ part(c, x, sideLimit, sideFall) &+ part(e, x, sideLimit, sideFall)
                let far = part(f, x, sideLimit, sideFall) &+ part(g, x, sideLimit, sideFall) &+ part(h, x, sideLimit, sideFall) &+ part(k, x, sideLimit, sideFall)
                sum = sum &+ near &* 2 &+ far
                if hasMain {
                    least = least.lesser(a.lesser(b)).lesser(c.lesser(e)).lesser(f.lesser(g).lesser(h.lesser(k)))
                    most = most.greater(there(a).greater(there(b))).greater(there(c).greater(there(e))).greater(there(f).greater(there(g)).greater(there(h).greater(there(k))))
                }
            }
            var v = x &+ (sum &+ 8 &+ sum &>> 15) &>> 4
            if hasMain, hasSide { v = v.greater(least).lesser(most) }
            if isColor {
                d.storeBytes(of: v.lowHalf, toByteOffset: i &* 2, as: SIMD4<Int16>.self); d.storeBytes(of: v.highHalf, toByteOffset: (i &+ stride) &* 2, as: SIMD4<Int16>.self)
                r &+= 2; i &+= 2 &* stride
            } else { VP9Pixels.store(v, &d, i); r &+= 1; i &+= stride }
        }
    }
}

/// Makes up for some of what was lost.
enum AV1Repairs {
    typealias S = SIMD8<Int16>
    typealias I = SIMD8<Int32>
    typealias U = SIMD8<UInt32>
    /// How many numbers a row needs, with some around it.
    static func line(_ w: Int) -> Int { (w + 32 + 15) & ~15 }

    /// A filter of seven rows and columns that is the same from both ends.
    static func sharpen(_ s: RawSpan, _ at: Int, _ step: Int, _ f: SIMD8<Int32>, _ w: Int, _ h: Int, _ bits: Int, _ d: inout MutableRawSpan, _ to: Int, _ stride: Int) {
        if bits == 8 { make(s, at, step, f, w, h, 8, &d, to, stride) } else { make(s, at, step, f, w, h, bits, &d, to, stride) }
    }
    @inline(__always) private static func make(_ s: RawSpan, _ at: Int, _ step: Int, _ f: SIMD8<Int32>, _ w: Int, _ h: Int, _ bits: Int, _ d: inout MutableRawSpan, _ to: Int, _ stride: Int) {
        let first: Int32 = bits == 12 ? 5 : 3, last = 14 &- first, low = 1 &<< (Int32(bits) &+ 6 &- first), high = 1 &<< (Int32(bits) &+ 8 &- first) &- 1, most: Int32 = 1 &<< Int32(bits) &- 1
        let v0 = f[0], v1 = f[1], v2 = f[2], v3 = 128 &- 2 &* (v0 &+ v1 &+ v2), h0 = f[3], h1 = f[4], h2 = f[5], h3 = 128 &- 2 &* (h0 &+ h1 &+ h2)
        /// The sum of seven numbers, of which two always count the same.
        @inline(__always) func sum(_ a: S, _ b: S, _ c: S, _ e: S, _ f: S, _ g: S, _ h: S, _ w0: Int32, _ w1: Int32, _ w2: Int32, _ w3: Int32) -> I {
            let x = (I(a) &+ I(h)) &* w0, y = (I(b) &+ I(g)) &* w1, z = (I(c) &+ I(f)) &* w2
            return x &+ y &+ z &+ I(e) &* w3
        }
        @inline(__always) func row(_ i: Int) -> S {
            let v = sum(VP9Pixels.load(s, i &- 3), VP9Pixels.load(s, i &- 2), VP9Pixels.load(s, i &- 1), VP9Pixels.load(s, i), VP9Pixels.load(s, i &+ 1), VP9Pixels.load(s, i &+ 2), VP9Pixels.load(s, i &+ 3), h0, h1, h2, h3)
            return S(low: ((v &+ 1 &<< (first &- 1)) &>> first &+ low).limited(high) &- low)
        }
        var x = 0
        while x < w {
            let i = at &+ x
            var a = row(i &- 3 &* step), b = row(i &- 2 &* step), c = row(i &- step), e = row(i), f = row(i &+ step), g = row(i &+ 2 &* step)
            for r in 0..<h {
                let k = row(i &+ (r &+ 3) &* step), v = sum(a, b, c, e, f, g, k, v0, v1, v2, v3)
                VP9Pixels.store(AV1Pixels.within((v &+ 1 &<< (last &- 1)) &>> last, most), &d, to &+ r &* stride &+ x)
                a = b; b = c; c = e; e = f; f = g; g = k
            }
            x &+= 8
        }
    }

    /// Mixes a part with one or two softer versions of it, which are as sharp as before where there is much contrast.
    /// - Parameter guides: Over how many pixels each is softened, and how strongly.
    static func guide(_ s: RawSpan, _ at: Int, _ step: Int, _ guides: SIMD4<Int32>, _ f: SIMD8<Int32>, _ w: Int, _ h: Int, _ bits: Int, _ d: inout MutableRawSpan, _ to: Int, _ stride: Int, _ sums: inout [Int32]) {
        // Pieces, so that all sums stay near.
        for x in Swift.stride(from: 0, to: w, by: 64) { piece(s, at + x, step, guides, f, min(w - x, 64), h, bits, &d, to + x, stride, &sums) }
    }
    private static func piece(_ s: RawSpan, _ at: Int, _ step: Int, _ guides: SIMD4<Int32>, _ f: SIMD8<Int32>, _ w: Int, _ h: Int, _ bits: Int, _ d: inout MutableRawSpan, _ to: Int, _ stride: Int, _ sums: inout [Int32]) {
        // Of each kind there are 66 rows of 80 numbers: what a pixel counts, and what is added to that. Then both softer versions.
        let line = 80, all = line * 68
        if sums.count < 4 * all { sums = [Int32](repeating: 0, count: 4 * all + 16) }
        let w0 = f[0], w1 = f[1], w2 = 128 - w0 - w1, most: Int32 = 1 << Int32(bits) - 1
        for pass in 0..<2 where guides[pass * 2] > 0 {
            boxes(s, at, step, Int(guides[pass * 2]), guides[pass * 2 + 1], w, h, bits, &sums, line, all)
            var m = sums.mutableSpan, o = m.mutableBytes
            let out = (2 &+ pass) &* all
            @inline(__always) func sum(_ b: borrowing RawSpan, _ i: Int) -> I { b.load(fromByteOffset: i &* 4, as: I.self) }
            for r in 0..<h {
                var c = 0
                while c < w {
                    let i = (r &+ 1) &* line &+ c &+ 1, p = I(VP9Pixels.load(s, at &+ r &* step &+ c))
                    @inline(__always) func both(_ b: borrowing RawSpan, _ i: Int) -> I {
                        if pass == 1 {
                            let near = sum(b, i) &+ sum(b, i &- 1) &+ sum(b, i &+ 1) &+ sum(b, i &- line) &+ sum(b, i &+ line), far = sum(b, i &- line &- 1) &+ sum(b, i &- line &+ 1) &+ sum(b, i &+ line &- 1) &+ sum(b, i &+ line &+ 1)
                            return near &* 4 &+ far &* 3
                        }
                        if r & 1 == 1 { return sum(b, i) &* 6 &+ (sum(b, i &- 1) &+ sum(b, i &+ 1)) &* 5 }
                        return (sum(b, i &- line) &+ sum(b, i &+ line)) &* 6 &+ (sum(b, i &- line &- 1) &+ sum(b, i &- line &+ 1) &+ sum(b, i &+ line &- 1) &+ sum(b, i &+ line &+ 1)) &* 5
                    }
                    let shift: Int32 = pass == 0 && r & 1 == 1 ? 8 : 9, v = (both(o.bytes, i) &* p &+ both(o.bytes, i &+ all) &+ 1 &<< (shift &- 1)) &>> shift
                    o.storeBytes(of: v, toByteOffset: (out &+ r &* line &+ c) &* 4, as: I.self)
                    c &+= 8
                }
            }
        }
        let b = sums.span.bytes
        for r in 0..<h {
            var c = 0
            while c < w {
                let u = I(VP9Pixels.load(s, at &+ r &* step &+ c)) &<< 4, i = r &* line &+ c
                let x = guides[0] > 0 ? b.load(fromByteOffset: (2 &* all &+ i) &* 4, as: I.self) : u, y = guides[2] > 0 ? b.load(fromByteOffset: (3 &* all &+ i) &* 4, as: I.self) : u
                let v = (u &* w1 &+ x &* w0 &+ y &* w2 &+ 1024) &>> 11, k = to &+ r &* stride &+ c, p = AV1Pixels.within(v, most)
                if w &- c < 8 { for n in 0..<w &- c { d.storeBytes(of: p[n], toByteOffset: (k &+ n) &* 2, as: Int16.self) } } else { VP9Pixels.store(p, &d, k) }
                c &+= 8
            }
        }
    }
    /// For each pixel, and those around, how much it counts itself, and what the mean of its neighbours adds.
    private static func boxes(_ s: RawSpan, _ at: Int, _ step: Int, _ r: Int, _ strength: Int32, _ w: Int, _ h: Int, _ bits: Int, _ sums: inout [Int32], _ line: Int, _ all: Int) {
        let n = UInt32((2 * r + 1) * (2 * r + 1)), n2 = n * n * UInt32(strength), scale = (1 << 20 + n2 / 2) / n2, part = (4096 + n / 2) / n, shift = UInt32(bits - 8), half: UInt32 = shift == 0 ? 0 : 1 << (shift - 1), half2: UInt32 = shift == 0 ? 0 : 1 << (2 * shift - 1)
        // Sums down come first, then those across.
        var one = InlineArray<88, UInt32>(repeating: 0), square = InlineArray<88, UInt32>(repeating: 0)
        for y in Swift.stride(from: -1, to: h + 1, by: r == 2 ? 2 : 1) {
            do {
                var a = one.mutableSpan, b = square.mutableSpan, oa = a.mutableBytes, ob = b.mutableBytes, c = 0
                while c < w &+ 2 &+ 2 &* r {
                    var x = U.zero, z = U.zero
                    for k in 0 &- r...r { let p = U(truncatingIfNeeded: I(VP9Pixels.load(s, at &+ (y &+ k) &* step &+ c &- 1 &- r))); x = x &+ p; z = z &+ p &* p }
                    oa.storeBytes(of: x, toByteOffset: c &* 4, as: U.self); ob.storeBytes(of: z, toByteOffset: c &* 4, as: U.self)
                    c &+= 8
                }
            }
            let a = one.span.bytes, b = square.span.bytes
            var m = sums.mutableSpan, o = m.mutableBytes, c = 0
            while c < w &+ 2 {
                var x = U.zero, z = U.zero
                for k in 0...2 &* r { x = x &+ a.load(fromByteOffset: (c &+ k) &* 4, as: U.self); z = z &+ b.load(fromByteOffset: (c &+ k) &* 4, as: U.self) }
                let e = (x &+ half) &>> shift, v = ((z &+ half2) &>> (2 &* shift)) &* n, u = e &* e, isMore = U(truncatingIfNeeded: SIMD8<Int32>(truncatingIfNeeded: u &- v) &>> 31), q = (((v &- u) & isMore) &* scale &+ 1 &<< 19) &>> 20
                var own = U.zero
                for k in 0..<8 { let t = q[k]; own[k] = t >= 255 ? 256 : t == 0 ? 1 : (t &<< 8 &+ t &>> 1) / (t &+ 1) }
                let rest = ((256 &- own) &* x &* part &+ 2048) &>> 12, i = (y &+ 1) &* line &+ c
                o.storeBytes(of: own, toByteOffset: i &* 4, as: U.self); o.storeBytes(of: rest, toByteOffset: (all &+ i) &* 4, as: U.self)
                c &+= 8
            }
        }
    }
}
