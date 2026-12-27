// Film/HEVCSmooth.swift
// Makes the edges between blocks softer where they would be seen, and corrects pixels, once a picture is complete.

extension HEVCBlocks {
    private typealias S = SIMD4<Int32>

    mutating func smooth() {
        for isDown in [true, false] {
            for c in 0..<(film.colorKind > 0 ? 3 : 1) { smoothEdges(c, isDown) }
        }
        if hasSoftening { for c in 0..<(film.colorKind > 0 ? 3 : 1) { correct(c) } }
    }

    /// How strong an edge is: 2 beside pixels that were guessed from others around them, 1 beside numbers or where motion differs, or 0.
    @inline(__always) private func strength(_ i: Int, _ before: Int, _ hasNumbers: Bool) -> Int {
        let a = notes[i], b = notes[before]
        if (a | b) & 2 != 0 { return 2 }
        if hasNumbers, (a | b) & 16 != 0 { return 1 }
        let m = moved[i], n = moved[before]
        if m == n { return 0 }
        @inline(__always) func isFar(_ a: SIMD2<Int16>, _ b: SIMD2<Int16>) -> Bool { abs(Int(a.x) &- Int(b.x)) > 3 || abs(Int(a.y) &- Int(b.y)) > 3 }
        let (p0, p1, q0, q1) = (m.pictures[0], m.pictures[1], n.pictures[0], n.pictures[1])
        if (p0 >= 0) == (p1 >= 0) {
            guard (q0 >= 0) == (q1 >= 0), p0 == q0 && p1 == q1 || p0 == q1 && p1 == q0 else { return 1 }
            let isStraight = isFar(m.v.lowHalf, n.v.lowHalf) || isFar(m.v.highHalf, n.v.highHalf), isCrossed = isFar(m.v.lowHalf, n.v.highHalf) || isFar(m.v.highHalf, n.v.lowHalf)
            return p0 == p1 ? isStraight && isCrossed ? 1 : 0 : p0 == q0 ? isStraight ? 1 : 0 : isCrossed ? 1 : 0
        }
        guard (q0 >= 0) != (q1 >= 0), max(p0, p1) == max(q0, q1) else { return 1 }
        return isFar(p0 >= 0 ? m.v.lowHalf : m.v.highHalf, q0 >= 0 ? n.v.lowHalf : n.v.highHalf) ? 1 : 0
    }

    private mutating func smoothEdges(_ c: Int, _ isDown: Bool) {
        // Edges are eight pixels apart, of colours too.
        let w = (film.width + 3) / 4, h = (film.height + 3) / 4, apart = c == 0 ? 2 : 4, shift = film.tree - 2
        let bits = c == 0 ? film.bits : film.colorBits, stride = c == 0 ? layout.stride : colorLayout, mask: UInt8 = isDown ? 5 : 10
        for y in Swift.stride(from: isDown ? 0 : apart, to: h, by: isDown ? 1 : apart) {
            for x in Swift.stride(from: isDown ? apart : 0, to: w, by: isDown ? apart : 1) {
                let i = y &* wide4 &+ x, e = edges[i] & mask
                if e == 0 { continue }
                let before = isDown ? i &- 1 : i &- wide4, b = strength(i, before, e & 3 != 0)
                if b == 0 || c > 0 && b < 2 { continue }
                let t = (y &>> shift) &* wide &+ x &>> shift, u = isDown ? (y &>> shift) &* wide &+ (x &- 1) &>> shift : ((y &- 1) &>> shift) &* wide &+ x &>> shift
                guard partOf[t] >= 0, partOf[u] >= 0 else { continue }
                let l = looks[Int(partOf[t])]
                if l.isSharp || t != u && (partOf[t] != partOf[u] && !l.joins || tileOf[t] != tileOf[u] && !l.joinsTiles) { continue }
                let near = (Int(scales[i]) &+ Int(scales[before]) &+ 1) &>> 1, keeps = (notes[before] & 8 != 0, notes[i] & 8 != 0)
                if c == 0 {
                    let beta = Int32(HEVCTables.beta[min(max(near + l.beta, 0), 51)]) << Int32(bits - 8), limit = Int32(HEVCTables.limits[min(max(near + 2 * (b - 1) + l.limit, 0), 53)]) << Int32(bits - 8)
                    Self.smoothBright(&planes[0], layout.start &+ y &* 4 &* stride &+ x &* 4, isDown ? 1 : stride, isDown ? stride : 1, beta, limit, keeps, bits)
                } else {
                    let q = Self.colorScale(near + l.colorOffsets[c - 1]), limit = Int32(HEVCTables.limits[min(max(q + 2 + l.limit, 0), 53)]) << Int32(bits - 8)
                    if limit > 0 { Self.smoothColor(&planes[c], layout.colorStart &+ y &* 2 &* stride &+ x &* 2, isDown ? 1 : stride, isDown ? stride : 1, limit, keeps, bits) }
                }
            }
        }
    }
    /// Smooths four pixels along an edge.
    /// - Parameters:
    ///   - across: From one pixel to the next across the edge, and `along` along it.
    ///   - keeps: Whether the pixels at either side must stay.
    private static func smoothBright(_ p: inout [UInt16], _ at: Int, _ across: Int, _ along: Int, _ beta: Int32, _ limit: Int32, _ keeps: (Bool, Bool), _ bits: Int) {
        var m = p.mutableSpan
        @inline(__always) func at4(_ k: Int, _ m: borrowing MutableSpan<UInt16>) -> S { let i = at &+ k &* across; return S(Int32(m[i]), Int32(m[i &+ along]), Int32(m[i &+ 2 &* along]), Int32(m[i &+ 3 &* along])) }
        @inline(__always) func far(_ a: S) -> S { let s = a &>> 31; return (a ^ s) &- s }
        let p3 = at4(-4, m), p2 = at4(-3, m), p1 = at4(-2, m), p0 = at4(-1, m), q0 = at4(0, m), q1 = at4(1, m), q2 = at4(2, m), q3 = at4(3, m)
        // Whether it is even at both sides is asked at the first and last of the four.
        let dp = far(p2 &- 2 &* p1 &+ p0), dq = far(q2 &- 2 &* q1 &+ q0), d = dp &+ dq
        if d[0] &+ d[3] >= beta { return }
        let flat = far(p3 &- p0) &+ far(q0 &- q3), step = far(p0 &- q0)
        @inline(__always) func isEven(_ k: Int) -> Bool { 2 &* d[k] < beta &>> 2 && flat[k] < beta &>> 3 && step[k] < (5 &* limit &+ 1) &>> 1 }
        @inline(__always) func limited(_ v: S, _ l: Int32) -> S { v.clamped(lowerBound: S(repeating: -l), upperBound: S(repeating: l)) }
        @inline(__always) func put(_ k: Int, _ v: S, _ m: inout MutableSpan<UInt16>) { let i = at &+ k &* across; for j in 0..<4 { m[i &+ j &* along] = UInt16(truncatingIfNeeded: v[j]) } }
        if isEven(0), isEven(3) {
            let l = 2 &* limit
            if !keeps.0 {
                put(-1, p0 &+ limited(((p2 &+ 2 &* p1 &+ 2 &* p0 &+ 2 &* q0 &+ q1 &+ 4) &>> 3) &- p0, l), &m)
                put(-2, p1 &+ limited(((p2 &+ p1 &+ p0 &+ q0 &+ 2) &>> 2) &- p1, l), &m)
                put(-3, p2 &+ limited(((2 &* p3 &+ 3 &* p2 &+ p1 &+ p0 &+ q0 &+ 4) &>> 3) &- p2, l), &m)
            }
            if !keeps.1 {
                put(0, q0 &+ limited(((p1 &+ 2 &* p0 &+ 2 &* q0 &+ 2 &* q1 &+ q2 &+ 4) &>> 3) &- q0, l), &m)
                put(1, q1 &+ limited(((p0 &+ q0 &+ q1 &+ q2 &+ 2) &>> 2) &- q1, l), &m)
                put(2, q2 &+ limited(((p0 &+ q0 &+ q1 &+ 3 &* q2 &+ 2 &* q3 &+ 4) &>> 3) &- q2, l), &m)
            }
            return
        }
        let most = S(repeating: 1 << Int32(bits) - 1), side = (beta &+ beta &>> 1) &>> 3
        let e = (9 &* (q0 &- p0) &- 3 &* (q1 &- p1) &+ 8) &>> 4, isOn = (far(e) &- 10 &* limit) &>> 31, v = limited(e, limit) & isOn
        @inline(__always) func within(_ v: S) -> S { v.clamped(lowerBound: .zero, upperBound: most) }
        if !keeps.0 {
            put(-1, within(p0 &+ v), &m)
            if dp[0] &+ dp[3] < side { put(-2, within(p1 &+ limited((((p2 &+ p0 &+ 1) &>> 1) &- p1 &+ v) &>> 1, limit &>> 1) & isOn), &m) }
        }
        if !keeps.1 {
            put(0, within(q0 &- v), &m)
            if dq[0] &+ dq[3] < side { put(1, within(q1 &+ limited((((q2 &+ q0 &+ 1) &>> 1) &- q1 &- v) &>> 1, limit &>> 1) & isOn), &m) }
        }
    }
    private static func smoothColor(_ p: inout [UInt16], _ at: Int, _ across: Int, _ along: Int, _ limit: Int32, _ keeps: (Bool, Bool), _ bits: Int) {
        var m = p.mutableSpan
        let most: Int32 = 1 << Int32(bits) - 1
        for k in 0..<2 {
            let i = at &+ k &* along, p1 = Int32(m[i &- 2 &* across]), p0 = Int32(m[i &- across]), q0 = Int32(m[i]), q1 = Int32(m[i &+ across])
            let v = min(max((((q0 &- p0) &<< 2) &+ p1 &- q1 &+ 4) &>> 3, -limit), limit)
            if !keeps.0 { m[i &- across] = UInt16(truncatingIfNeeded: min(max(p0 &+ v, 0), most)) }
            if !keeps.1 { m[i] = UInt16(truncatingIfNeeded: min(max(q0 &- v, 0), most)) }
        }
    }

    // MARK: - Corrections

    /// Changes pixels as each of the largest blocks says, from what they were before any was changed.
    private mutating func correct(_ c: Int) {
        let source = planes[c], half = c == 0 ? 0 : 1, size = 1 << (film.tree - half), stride = c == 0 ? layout.stride : colorLayout, start = c == 0 ? layout.start : layout.colorStart
        let w = film.width >> half, h = film.height >> half, bits = c == 0 ? film.bits : film.colorBits, most = Int16(1 << bits - 1)
        for by in 0..<high {
            for bx in 0..<wide {
                let t = by * wide + bx, s = softenings[t]
                if s.kinds[c] == 0 || partOf[t] < 0 { continue }
                let x0 = bx * size, y0 = by * size, x1 = min(x0 + size, w), y1 = min(y0 + size, h), o = s.offsets[c]
                if s.kinds[c] == 1 { Self.correct(source, &planes[c], start, stride, x0, y0, x1, y1, Int(s.places[c]), o, bits) } else {
                    let step = [(1, 0), (0, 1), (1, 1), (-1, 1)][Int(s.places[c])]
                    // At the edges of the picture, and of what mustn't know of each other, nothing is changed.
                    var left = x0, right = x1, top = y0, bottom = y1
                    if step.0 != 0 { if x0 == 0 { left += 1 }; if x1 == w { right -= 1 } }
                    if step.1 != 0 { if y0 == 0 { top += 1 }; if y1 == h { bottom -= 1 } }
                    if left < right { Self.correct(source, &planes[c], start, stride, left, top, right, bottom, step.1 * stride + step.0, o, most) }
                    if !isJoined(t, bx, by) { restore(source, c, bx, by, x0, y0, x1, y1, start, stride, step) }
                }
                if hasKept { keep(source, c, x0, y0, x1, y1, start, stride, half) }
            }
        }
    }
    private static func correct(_ from: [UInt16], _ p: inout [UInt16], _ start: Int, _ stride: Int, _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ first: Int, _ o: SIMD4<Int16>, _ bits: Int) {
        var all = InlineArray<32, Int16>(repeating: 0)
        for k in 0..<4 { all[(first + k) & 31] = o[k] }
        let most = 1 << bits - 1, s = from.span
        var m = p.mutableSpan
        for y in y0..<y1 { for x in x0..<x1 { let i = start &+ y &* stride &+ x, v = Int(s[i]); m[i] = UInt16(truncatingIfNeeded: min(max(v &+ Int(all[(v &>> (bits &- 5)) & 31]), 0), most)) } }
    }
    private static func correct(_ from: [UInt16], _ p: inout [UInt16], _ start: Int, _ stride: Int, _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ step: Int, _ o: SIMD4<Int16>, _ most: Int16) {
        typealias W = WideBlocks.S
        let s = from.span.bytes
        var m = p.mutableSpan
        var d = m.mutableBytes
        @inline(__always) func isLess(_ a: W, _ b: W) -> W { (a &- b) &>> 15 }
        for y in y0..<y1 {
            var x = x0
            while x < x1 {
                let i = start &+ y &* stride &+ x, v = WideBlocks.load(s, i), a = WideBlocks.load(s, i &- step), b = WideBlocks.load(s, i &+ step)
                // From -2, where both neighbours are brighter, to 2.
                let e = isLess(v, a) &- isLess(a, v) &+ isLess(v, b) &- isLess(b, v)
                let isLow2 = isLess(e, W(repeating: -1)), isLow = isLess(e, .zero) & ~isLow2, isHigh2 = isLess(W(repeating: 1), e), isHigh = isLess(.zero, e) & ~isHigh2
                let add = isLow2 & o[0] | isLow & o[1] | isHigh & o[2] | isHigh2 & o[3], r = WideBlocks.within(v &+ add, most)
                if x &+ 8 <= x1 { d.storeBytes(of: r, toByteOffset: i &* 2, as: W.self) } else { for k in 0..<x1 &- x { d.storeBytes(of: r[k], toByteOffset: (i &+ k) &* 2, as: Int16.self) } }
                x &+= 8
            }
        }
    }
    /// Whether a block knows of all blocks around it.
    private func isJoined(_ t: Int, _ bx: Int, _ by: Int) -> Bool {
        for y in max(by - 1, 0)...min(by + 1, high - 1) { for x in max(bx - 1, 0)...min(bx + 1, wide - 1) where !joins(t, y * wide + x) { return false } }
        return true
    }
    private func joins(_ a: Int, _ b: Int) -> Bool {
        if a == b || partOf[b] < 0 { return true }
        let l = looks[Int(partOf[a])]
        if tileOf[a] != tileOf[b], !l.joinsTiles { return false }
        // Of two parts the later one says.
        return partOf[a] == partOf[b] || looks[Int(max(partOf[a], partOf[b]))].joins
    }
    /// Puts pixels back at the sides from which a block mustn't know its neighbours.
    private mutating func restore(_ from: [UInt16], _ c: Int, _ bx: Int, _ by: Int, _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ start: Int, _ stride: Int, _ step: (Int, Int)) {
        let t = by * wide + bx
        for y in y0..<y1 {
            for x in x0..<x1 where y == y0 || y == y1 - 1 || x == x0 || x == x1 - 1 {
                for k in [-1, 1] {
                    let nx = x + k * step.0, ny = y + k * step.1, ox = bx + (nx < x0 ? -1 : nx >= x1 ? 1 : 0), oy = by + (ny < y0 ? -1 : ny >= y1 ? 1 : 0)
                    if ox < 0 || oy < 0 || ox >= wide || oy >= high { continue }
                    if !joins(t, oy * wide + ox) { planes[c][start + y * stride + x] = from[start + y * stride + x] }
                }
            }
        }
    }
    /// Puts pixels back that must stay as they are.
    private mutating func keep(_ from: [UInt16], _ c: Int, _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ start: Int, _ stride: Int, _ half: Int) {
        let unit = 4 >> half
        for y in Swift.stride(from: y0, to: y1, by: unit) { for x in Swift.stride(from: x0, to: x1, by: unit) where notes[(y / unit) * wide4 + x / unit] & 8 != 0 {
            for j in 0..<unit { for i in 0..<unit { planes[c][start + (y + j) * stride + x + i] = from[start + (y + j) * stride + x + i] } }
        } }
    }
}
