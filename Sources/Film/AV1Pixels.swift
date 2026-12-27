// Film/AV1Pixels.swift
// Pixels of AV1 films: from between those of other pictures, and from around a block.

import SIMDKit

enum AV1Pixels {
    typealias S = SIMD8<Int16>
    typealias I = SIMD8<Int32>
    @inline(__always) static func load(_ d: borrowing RawSpan, _ i: Int) -> S { VP9Pixels.load(d, i) }
    @inline(__always) static func store(_ v: S, _ d: inout MutableRawSpan, _ i: Int) { VP9Pixels.store(v, &d, i) }
    @inline(__always) static func within(_ v: S, _ most: Int16) -> S { v.limited(0, most) }
    @inline(__always) static func within(_ v: I, _ most: Int32) -> S { S(low: v.limited(most)) }
    @inline(__always) static func smaller(_ a: S, _ b: S) -> S { a.lesser(b) }
    @inline(__always) static func larger(_ a: S, _ b: S) -> S { a.greater(b) }

    // MARK: - From other pictures

    /// Eight factors, half as large as in the specification, where all are even.
    typealias Taps = SIMD8<Int16>
    /// What is still to be mixed has more bits. This much is taken away, so that 16 are enough.
    static let middle: Int16 = 8192

    @inline(__always) private static func sum(_ t: Taps, _ v0: S, _ v1: S, _ v2: S, _ v3: S, _ v4: S, _ v5: S, _ v6: S, _ v7: S) -> S {
        v0 &* t[0] &+ v1 &* t[1] &+ v2 &* t[2] &+ v3 &* t[3] &+ (v4 &* t[4] &+ v5 &* t[5] &+ v6 &* t[6] &+ v7 &* t[7])
    }
    @inline(__always) private static func wideSum(_ t: Taps, _ v0: S, _ v1: S, _ v2: S, _ v3: S, _ v4: S, _ v5: S, _ v6: S, _ v7: S) -> I {
        let a = I(v0) &* Int32(t[0]) &+ I(v1) &* Int32(t[1]) &+ I(v2) &* Int32(t[2]) &+ I(v3) &* Int32(t[3])
        return a &+ I(v4) &* Int32(t[4]) &+ I(v5) &* Int32(t[5]) &+ I(v6) &* Int32(t[6]) &+ I(v7) &* Int32(t[7])
    }

    /// Brings pixels from another picture, from between its pixels where there are factors for that.
    /// - Parameters:
    ///   - isMixed: Whether more is done with them. Then they keep more bits.
    ///   - step: How far apart rows are there, and `stride` how far here.
    static func fetch(_ d: RawSpan, _ at: Int, _ step: Int, _ across: Taps?, _ down: Taps?, _ w: Int, _ h: Int, _ bits: Int, isMixed: Bool, _ out: inout MutableRawSpan, _ to: Int, _ stride: Int) {
        // Everything is made once for each of these, so that nothing is asked inside.
        switch (bits == 8, isMixed) {
        case (true, false): make(d, at, step, across, down, w, h, 8, false, &out, to, stride)
        case (true, true): make(d, at, step, across, down, w, h, 8, true, &out, to, stride)
        case (false, false): make(d, at, step, across, down, w, h, bits, false, &out, to, stride)
        case (false, true): make(d, at, step, across, down, w, h, bits, true, &out, to, stride)
        }
    }
    @inline(__always) private static func make(_ d: RawSpan, _ at: Int, _ step: Int, _ across: Taps?, _ down: Taps?, _ w: Int, _ h: Int, _ bits: Int, _ isMixed: Bool, _ out: inout MutableRawSpan, _ to: Int, _ stride: Int) {
        /// How many bits are left out after the first direction, and how many more numbers have after that than pixels.
        let first = bits == 12 ? 4 : 2, fine = 6 &- first, n = (w &+ 7) &>> 3, most = Int16(truncatingIfNeeded: 1 &<< bits &- 1)
        @inline(__always) func between(_ t: Taps, _ i: Int) -> S {
            let q = d.load(fromByteOffset: i &* 2, as: SIMD16<Int16>.self), a = q.eight(from: 0), b = q.eight(from: 1), c = q.eight(from: 2), e = q.eight(from: 3), f = q.eight(from: 4), g = q.eight(from: 5), h = q.eight(from: 6), k = q.eight(from: 7)
            return bits == 8 ? (sum(t, a, b, c, e, f, g, h, k) &+ 2) &>> 2 : S(low: (wideSum(t, a, b, c, e, f, g, h, k) &+ 1 &<< Int32(first &- 1)) &>> Int32(first))
        }
        /// Finishes what went in one direction only.
        @inline(__always) func put(_ v: S, _ out: inout MutableRawSpan, _ i: Int) {
            store(isMixed ? v &- middle : within((v &+ 1 &<< Int16(fine &- 1)) &>> Int16(fine), most), &out, i)
        }
        /// Goes down eight columns. Each row is only taken once.
        @inline(__always) func fall(_ u: Taps, _ k: Int, _ out: inout MutableRawSpan, _ row: (Int) -> S, _ finish: (S, S, S, S, S, S, S, S) -> S) {
            var v0 = row(0), v1 = row(1), v2 = row(2), v3 = row(3), v4 = row(4), v5 = row(5), v6 = row(6), i = to &+ k &* 8
            for r in 0..<h {
                let v7 = row(r &+ 7)
                store(finish(v0, v1, v2, v3, v4, v5, v6, v7), &out, i)
                v0 = v1; v1 = v2; v2 = v3; v3 = v4; v4 = v5; v5 = v6; v6 = v7
                i &+= stride
            }
        }
        switch (across, down) {
        case (nil, nil): for r in 0..<h { for k in 0..<n {
            let v = load(d, at &+ r &* step &+ k &* 8)
            store(isMixed ? v &<< Int16(fine) &- middle : v, &out, to &+ r &* stride &+ k &* 8)
        } }
        case (let t?, nil): for r in 0..<h { for k in 0..<n { put(between(t, at &+ r &* step &- 3 &+ k &* 8), &out, to &+ r &* stride &+ k &* 8) } }
        case (nil, let u?):
            for k in 0..<n {
                let from = at &- 3 &* step &+ k &* 8
                fall(u, k, &out) { load(d, from &+ $0 &* step) } _: { a, b, c, e, f, g, h, k in
                    if bits == 8 { let s = sum(u, a, b, c, e, f, g, h, k); return isMixed ? (s &+ 2) &>> 2 &- middle : ((s &+ 32) &>> 6).limited }
                    let s = wideSum(u, a, b, c, e, f, g, h, k)
                    return isMixed ? S(low: (s &+ 1 &<< Int32(first &- 1)) &>> Int32(first)) &- middle : within((s &+ 32) &>> 6, Int32(most))
                }
            }
        case (let t?, let u?):
            for k in 0..<n {
                let from = at &- 3 &* step &+ k &* 8 &- 3
                fall(u, k, &out) { between(t, from &+ $0 &* step) } _: { a, b, c, e, f, g, h, k in
                    let s = wideSum(u, a, b, c, e, f, g, h, k), last = Int32(6 &+ fine)
                    return isMixed ? S(low: (s &+ 32) &>> 6 &- Int32(middle)) : within((s &+ 1 &<< (last &- 1)) &>> last, Int32(most))
                }
            }
        }
    }
    /// The same from a picture of another size: every pixel comes from its own place.
    /// - Parameters:
    ///   - row: Where a row begins, and whether that can be before the first.
    ///   - start: The first pixel, in 1024ths, across and down, and `step` how far it is to the next one.
    ///   - filters: The factors down and across, 16 times eight each.
    static func fetch(_ row: (Int, inout InlineArray<144, Int16>) -> Void, _ start: SIMD2<Int>, _ step: SIMD2<Int>, _ across: Int, _ down: Int, _ taps: Span<SIMD8<Int16>>, _ w: Int, _ h: Int, _ bits: Int, isMixed: Bool,
                      _ room: inout [Int16], _ out: inout MutableRawSpan, _ to: Int, _ stride: Int) {
        let first = bits == 12 ? 4 : 2, fine = 6 - first, rows = ((h - 1) * step.y + 1023) >> 10 + 8, most = 1 << bits - 1
        if room.count < rows * w { room = [Int16](repeating: 0, count: rows * w) }
        var line = InlineArray<144, Int16>(repeating: 0)
        for r in 0..<rows {
            row(start.y >> 10 + r - 3, &line)
            for c in 0..<w {
                let p = start.x + step.x * c, t = taps[across &+ (p &>> 6) & 15], i = p &>> 10 &- start.x &>> 10
                var sum = 0
                for k in 0..<8 { sum &+= Int(t[k]) &* Int(line[i &+ k]) }
                room[r &* w &+ c] = Int16(truncatingIfNeeded: (sum &+ 1 &<< (first &- 1)) &>> first)
            }
        }
        for r in 0..<h {
            let p = start.y & 1023 + step.y * r, t = taps[down &+ (p &>> 6) & 15], i = p &>> 10
            for c in 0..<w {
                var sum = 0
                for k in 0..<8 { sum &+= Int(t[k]) &* Int(room[(i &+ k) &* w &+ c]) }
                let v = isMixed ? (sum &+ 32) &>> 6 &- Int(middle) : min(max((sum &+ 1 &<< (5 &+ fine)) &>> (6 &+ fine), 0), most)
                out.storeBytes(of: Int16(truncatingIfNeeded: v), toByteOffset: (to &+ r &* stride &+ c) &* 2, as: Int16.self)
            }
        }
    }
    /// Eight by eight pixels of a picture that was turned.
    /// - Parameters:
    ///   - at: Where the middle is in `d`.
    ///   - x: How far it is from there in both directions, in 65536ths.
    static func bend(_ d: RawSpan, _ at: Int, _ step: Int, _ x: SIMD2<Int32>, _ slants: SIMD4<Int32>, _ taps: Span<SIMD8<Int16>>, _ bits: Int, isMixed: Bool, _ out: inout MutableRawSpan, _ to: Int, _ stride: Int) {
        let first: Int32 = bits == 12 ? 5 : 3
        var room = InlineArray<15, S>(repeating: .zero)
        for r in 0..<15 {
            var v = I.zero
            for c in 0..<8 {
                let t = taps[Int((x.x &+ slants.x &* Int32(c &- 4) &+ slants.y &* Int32(r &- 7) &+ 512) &>> 10) &+ 64]
                v[c] = (I(t) &* I(load(d, at &+ (r &- 7) &* step &+ c &- 7))).wrappedSum()
            }
            room[r] = S(low: (v &+ 1 &<< (first &- 1)) &>> first)
        }
        let last = isMixed ? 7 : 14 &- first, most: Int32 = 1 &<< Int32(bits) &- 1
        for r in 0..<8 {
            var v = I.zero
            for k in 0..<8 {
                // One factor for each column.
                var f = S.zero
                for c in 0..<8 { f[c] = taps[Int((x.y &+ slants.z &* Int32(c &- 4) &+ slants.w &* Int32(r &- 4) &+ 512) &>> 10) &+ 64][k] }
                v = v &+ I(f) &* I(room[r &+ k])
            }
            v = (v &+ 1 &<< (last &- 1)) &>> last
            store(isMixed ? S(low: v &- Int32(middle)) : within(v, most), &out, to &+ r &* stride)
        }
    }

    // MARK: - Two become one

    /// The mean of both.
    static func mix(_ a: RawSpan, _ b: RawSpan, _ step: Int, _ w: Int, _ h: Int, _ bits: Int, _ out: inout MutableRawSpan, _ to: Int, _ stride: Int) {
        let shift: Int16 = bits == 12 ? 2 : 4, half: Int16 = 1 &<< (shift &- 1), base = middle &>> shift, most: Int16 = 1 &<< Int16(bits) &- 1
        for r in 0..<h {
            var c = 0
            while c < w {
                let x = load(a, r &* step &+ c), y = load(b, r &* step &+ c), m = x & y &+ (x ^ y) &>> 1
                store(within((m &+ half) &>> shift &+ base, most), &out, to &+ r &* stride &+ c)
                c &+= 8
            }
        }
    }
    /// The same with weights that make 16 together.
    static func mix(_ a: RawSpan, _ b: RawSpan, _ weight: Int32, _ step: Int, _ w: Int, _ h: Int, _ bits: Int, _ out: inout MutableRawSpan, _ to: Int, _ stride: Int) {
        let shift: Int32 = bits == 12 ? 6 : 8, half: Int32 = 1 &<< (shift &- 1) &+ Int32(middle) &* 16, most: Int32 = 1 &<< Int32(bits) &- 1
        for r in 0..<h {
            var c = 0
            while c < w {
                let v = I(load(a, r &* step &+ c)) &* weight &+ I(load(b, r &* step &+ c)) &* (16 &- weight)
                store(within((v &+ half) &>> shift, most), &out, to &+ r &* stride &+ c)
                c &+= 8
            }
        }
    }
    /// The weights of a mask, each up to 64, for eight pixels.
    @inline(__always) private static func weights(_ m: RawSpan, _ at: Int, _ step: Int, isHalf: Bool) -> S {
        if !isHalf { return S(m.load(fromByteOffset: at, as: SIMD8<UInt8>.self)) }
        let a = m.load(fromByteOffset: at, as: SIMD16<UInt8>.self), b = m.load(fromByteOffset: at &+ step, as: SIMD16<UInt8>.self)
        return (S(a.evenHalf) &+ S(a.oddHalf) &+ S(b.evenHalf) &+ S(b.oddHalf) &+ 2) &>> 2
    }
    /// The same with a mask.
    /// - Parameters:
    ///   - from: Where the mask begins, and `line` is how long its rows are.
    ///   - isHalf: Whether it has four weights for each pixel.
    static func mix(_ a: RawSpan, _ b: RawSpan, _ mask: RawSpan, _ from: Int, _ line: Int, isHalf: Bool, _ step: Int, _ w: Int, _ h: Int, _ bits: Int, _ out: inout MutableRawSpan, _ to: Int, _ stride: Int) {
        let shift: Int32 = bits == 12 ? 8 : 10, half: Int32 = 1 &<< (shift &- 1) &+ Int32(middle) &* 64, most: Int32 = 1 &<< Int32(bits) &- 1, scale = isHalf ? 2 : 1
        for r in 0..<h {
            var c = 0
            while c < w {
                let m = I(weights(mask, from &+ (r &* line &+ c) &* scale, line, isHalf: isHalf)), x = I(load(a, r &* step &+ c)), y = I(load(b, r &* step &+ c))
                store(within((y &* 64 &+ m &* (x &- y) &+ half) &>> shift, most), &out, to &+ r &* stride &+ c)
                c &+= 8
            }
        }
    }
    /// Mixes what is there with other pixels.
    /// - Parameter weight: How much of what is there is left of 64, for eight pixels of a row.
    @inline(__always) static func blend(_ a: RawSpan, _ step: Int, _ w: Int, _ h: Int, _ out: inout MutableRawSpan, _ to: Int, _ stride: Int, _ weight: (Int, Int) -> S) {
        for r in 0..<h {
            var c = 0
            while c < w {
                let i = to &+ r &* stride &+ c, x = I(load(out.bytes, i)), y = I(load(a, r &* step &+ c)), v = S(low: (y &* 64 &+ I(weight(r, c)) &* (x &- y) &+ 32) &>> 6)
                if w &- c < 8 { for k in 0..<w &- c { out.storeBytes(of: v[k], toByteOffset: (i &+ k) &* 2, as: Int16.self) } } else { store(v, &out, i) }
                c &+= 8
            }
        }
    }
    static func blend(_ a: RawSpan, _ mask: RawSpan, _ from: Int, _ line: Int, isHalf: Bool, _ step: Int, _ w: Int, _ h: Int, _ out: inout MutableRawSpan, _ to: Int, _ stride: Int) {
        let scale = isHalf ? 2 : 1
        blend(a, step, w, h, &out, to, stride) { weights(mask, from &+ ($0 &* line &+ $1) &* scale, line, isHalf: isHalf) }
    }
    /// Where two differ much, the first one counts more, or the second.
    static func difference(_ a: RawSpan, _ b: RawSpan, _ step: Int, _ w: Int, _ h: Int, _ bits: Int, isOther: Bool, _ out: inout MutableRawSpan) {
        let shift = Int32(bits == 12 ? 6 : bits - 8 + 4)
        for r in 0..<h {
            var c = 0
            while c < w {
                let d = I(load(a, r &* step &+ c)) &- I(load(b, r &* step &+ c)), s = d &>> 31, n = (((d ^ s) &- s) &+ 1 &<< (shift &- 1)) &>> shift
                let m = S(low: (n &>> 4 &+ 38).limited(64))
                out.storeBytes(of: SIMD8<UInt8>(low: isOther ? 64 &- m : m), toByteOffset: r &* step &+ c, as: SIMD8<UInt8>.self)
                c &+= 8
            }
        }
    }

    // MARK: - From around a block

    /// What is above a block, or at the left. The corner is at 15, and the first pixel follows it.
    typealias Line = InlineArray<160, Int16>

    @inline(__always) static func row(_ e: borrowing Line, _ i: Int) -> S {
        let s = e.span.bytes
        return load(s, i)
    }
    /// Fills a block with one number.
    static func fill(_ v: Int, _ w: Int, _ h: Int, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        let v = S(repeating: Int16(truncatingIfNeeded: v))
        for y in 0..<h { var x = 0; while x < w { store(v, &d, at &+ y &* stride &+ x); x &+= 8 } }
    }
    /// The mean of what is around it.
    static func average(_ a: borrowing Line, _ l: borrowing Line, hasUp: Bool, hasLeft: Bool, _ w: Int, _ h: Int, _ bits: Int) -> Int {
        var s = 0
        if hasUp { for i in 16..<16 + w { s &+= Int(a[i]) } }
        if hasLeft { for i in 16..<16 + h { s &+= Int(l[i]) } }
        let n = (hasUp ? w : 0) + (hasLeft ? h : 0)
        return n == 0 ? 1 << (bits - 1) : (s + n >> 1) / n
    }
    static func down(_ a: borrowing Line, _ w: Int, _ h: Int, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        var x = 0
        while x < w { let v = row(a, 16 &+ x); for y in 0..<h { store(v, &d, at &+ y &* stride &+ x) }; x &+= 8 }
    }
    static func across(_ l: borrowing Line, _ w: Int, _ h: Int, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        for y in 0..<h { let v = S(repeating: l[16 &+ y]); var x = 0; while x < w { store(v, &d, at &+ y &* stride &+ x); x &+= 8 } }
    }
    /// From one side to the other, down, across or both.
    /// - Parameter mode: 9 is both, 10 down and 11 across.
    static func fade(_ mode: Int, _ a: borrowing Line, _ l: borrowing Line, _ w: Int, _ h: Int, _ weights: Span<UInt8>, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        let last = Int32(l[15 &+ h]), end = Int32(a[15 &+ w]), f = weights.bytes
        for y in 0..<h {
            let wy = Int32(weights[h &- 4 &+ y]), left = Int32(l[16 &+ y])
            var x = 0
            while x < w {
                let wx = I(S(f.load(fromByteOffset: w &- 4 &+ x, as: SIMD8<UInt8>.self))), v: I
                switch mode {
                case 9: v = (I(row(a, 16 &+ x)) &* wy &+ (256 &- wy) &* last &+ wx &* left &+ (256 &- wx) &* end &+ 256) &>> 9
                case 10: v = (I(row(a, 16 &+ x)) &* wy &+ (256 &- wy) &* last &+ 128) &>> 8
                default: v = (wx &* left &+ (256 &- wx) &* end &+ 128) &>> 8
                }
                store(S(low: v), &d, at &+ y &* stride &+ x)
                x &+= 8
            }
        }
    }
    /// Whatever is nearest to where left, above and the corner lead: one of the three.
    static func nearest(_ a: borrowing Line, _ l: borrowing Line, _ w: Int, _ h: Int, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        let c = a[15]
        for y in 0..<h {
            let left = l[16 &+ y]
            var x = 0
            while x < w {
                let up = row(a, 16 &+ x), toLeft = (up &- c).size, toUp = S(repeating: abs(left &- c)), toCorner = (up &+ left &- 2 &* c).size
                let isLeft = ~((toUp &- toLeft) &>> 15 | (toCorner &- toLeft) &>> 15), isUp = ~((toCorner &- toUp) &>> 15)
                store(isLeft & left | ~isLeft & (isUp & up | ~isUp & c), &d, at &+ y &* stride &+ x)
                x &+= 8
            }
        }
    }
    /// Four by two pixels after the other, each from the seven around them.
    static func smooth(_ mode: Int, _ a: borrowing Line, _ l: borrowing Line, _ w: Int, _ h: Int, _ bits: Int, _ taps: Span<Int8>, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        let most: Int32 = 1 << Int32(bits) - 1
        for y in Swift.stride(from: 0, to: h, by: 2) { for x in Swift.stride(from: 0, to: w, by: 4) {
            let i = at + y * stride + x
            @inline(__always) func pixel(_ i: Int) -> Int16 { d.bytes.load(fromByteOffset: i &* 2, as: Int16.self) }
            var p = SIMD8<Int32>.zero
            for k in 0..<5 { p[k] = Int32(y == 0 ? a[15 &+ x &+ k] : x == 0 && k == 0 ? l[15 &+ y] : pixel(i &- stride &+ k &- 1)) }
            for k in 0..<2 { p[5 &+ k] = Int32(x == 0 ? l[16 &+ y &+ k] : pixel(i &+ k &* stride &- 1)) }
            for k in 0..<8 {
                var s: Int32 = 0
                for m in 0..<7 { s &+= Int32(taps[(mode &* 8 &+ k) &* 7 &+ m]) &* p[m] }
                let v = s < 0 ? 0 : (s &+ 8) &>> 4
                d.storeBytes(of: Int16(truncatingIfNeeded: min(v, most)), toByteOffset: (i &+ (k &>> 2) &* stride &+ k & 3) &* 2, as: Int16.self)
            }
        } }
    }

    /// Makes a line softer.
    static func soften(_ e: inout Line, _ n: Int, _ strength: Int) {
        if strength == 0 { return }
        // What is outside is like the corner and like the last one.
        let old = e, a: Int32 = strength == 3 ? 2 : 0, b: Int32 = strength == 2 ? 5 : 4, c: Int32 = strength == 1 ? 8 : strength == 2 ? 6 : 4
        @inline(__always) func at(_ i: Int) -> Int32 { Int32(old[15 &+ min(max(i, 0), n &- 1)]) }
        for i in 1..<max(n, 1) { e[15 &+ i] = Int16(truncatingIfNeeded: ((at(i &- 2) &+ at(i &+ 2)) &* a &+ (at(i &- 1) &+ at(i &+ 1)) &* b &+ at(i) &* c &+ 8) &>> 4) }
    }
    /// Puts another number between each two.
    static func double(_ e: inout Line, _ n: Int, _ bits: Int) {
        let old = e, most: Int32 = 1 << Int32(bits) - 1
        @inline(__always) func at(_ i: Int) -> Int32 { Int32(old[15 &+ min(max(i, 0), n)]) }
        e[14] = old[15]
        for i in 0..<n {
            let s = 9 &* (at(i) &+ at(i &+ 1)) &- at(i &- 1) &- at(i &+ 2)
            // Behind the last one it stays the same.
            e[15 &+ 2 &* i] = Int16(truncatingIfNeeded: min(max((s &+ 8) &>> 4, 0), most)); e[16 &+ 2 &* i] = Int16(truncatingIfNeeded: at(i &+ 1))
        }
        for i in 15 + 2 * n..<33 + 2 * n { e[i] = old[15 + n] }
    }
    /// Between two numbers, in 32nds.
    @inline(__always) private static func between(_ a: S, _ b: S, _ f: Int16, _ bits: Int) -> S {
        if bits < 12 { return (a &* (32 &- f) &+ b &* f &+ 16) &>> 5 }
        return S(low: (I(a) &* Int32(32 &- f) &+ I(b) &* Int32(f) &+ 16) &>> 5)
    }
    /// Eight numbers from a line, or every other one of twice as many, and those after them.
    @inline(__always) private static func pick(_ e: borrowing Line, _ i: Int, _ isDouble: Bool, _ f: Int16, _ bits: Int) -> S {
        if !isDouble { return between(row(e, i), row(e, i &+ 1), f, bits) }
        let x = row(e, i), y = row(e, i &+ 8)
        return between(S(x[0], x[2], x[4], x[6], y[0], y[2], y[4], y[6]), S(x[1], x[3], x[5], x[7], y[1], y[3], y[5], y[7]), f, bits)
    }
    /// Along a slant that only comes from one side. Each row is some 64ths farther along the line.
    static func slant(_ e: borrowing Line, _ dx: Int, isDouble: Bool, _ w: Int, _ h: Int, _ bits: Int, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        let up = isDouble ? 1 : 0, most = (w &+ h &- 1) &<< up
        for y in 0..<h {
            let i = (y &+ 1) &* dx, base = i &>> (6 &- up), f = Int16(truncatingIfNeeded: (i &<< up) &>> 1 & 31)
            var x = 0
            while x < w { store(pick(e, 16 &+ min(base &+ x &<< up, most), isDouble, f, bits), &d, at &+ y &* stride &+ x); x &+= 8 }
        }
    }
    /// Along a slant that comes from both.
    static func slant(_ a: borrowing Line, _ l: borrowing Line, _ dx: Int, _ dy: Int, _ isDouble: (above: Bool, left: Bool), _ w: Int, _ h: Int, _ bits: Int, _ room: inout [Int16], _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        let up = isDouble.above ? 1 : 0, side = isDouble.left ? 1 : 0
        do {
            // From the left, with rows and columns exchanged.
            var s = room.mutableSpan, r = s.mutableBytes
            for x in 0..<w {
                let i = 0 &- (x &+ 1) &* dy, base = i &>> (6 &- side), f = Int16(truncatingIfNeeded: (i &<< side) &>> 1 & 31)
                var y = 0
                while y < h { let k = base &+ y &<< side; if k &+ 7 &<< side >= -2 { store(pick(l, 16 &+ max(k, -16), isDouble.left, f, bits), &r, x &* 64 &+ y) }; y &+= 8 }
            }
        }
        turn(room.span.bytes, w, h, &d, at, stride)
        for y in 0..<h {
            let i = 0 &- (y &+ 1) &* dx, base = i &>> (6 &- up), f = Int16(truncatingIfNeeded: (i &<< up) &>> 1 & 31), first = max((63 &- i) &>> 6 &- 1, 0)
            var x = first & ~7
            while x < w {
                let v = pick(a, 16 &+ max(base &+ x &<< up, -16), isDouble.above, f, bits), to = at &+ y &* stride &+ x
                if x >= first { store(v, &d, to) } else {
                    let m = (S(0, 1, 2, 3, 4, 5, 6, 7) &- Int16(truncatingIfNeeded: first &- x)) &>> 15
                    store(load(d.bytes, to) & m | v & ~m, &d, to)
                }
                x &+= 8
            }
        }
    }
    /// The same as from above, but from the left.
    static func slantLeft(_ l: borrowing Line, _ dy: Int, isDouble: Bool, _ w: Int, _ h: Int, _ bits: Int, _ room: inout [Int16], _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        do { var s = room.mutableSpan, r = s.mutableBytes; slant(l, dy, isDouble: isDouble, h, w, bits, &r, 0, 64) }
        turn(room.span.bytes, w, h, &d, at, stride)
    }
    /// Rows, of which each has 64 numbers, become columns.
    private static func turn(_ s: RawSpan, _ w: Int, _ h: Int, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        var x = 0
        while x < w {
            var y = 0
            while y < h {
                var v = VP9Pixels.Eight(s, x &* 64 &+ y, 64)
                v.turn()
                if h == 4 { store(v.a, &d, at &+ x); store(v.b, &d, at &+ stride &+ x); store(v.c, &d, at &+ 2 &* stride &+ x); store(v.d, &d, at &+ 3 &* stride &+ x) } else { v.store(&d, at &+ y &* stride &+ x, stride) }
                y &+= 8
            }
            x &+= 8
        }
    }
    /// The brightness of each pixel of a colour, eight times as large, 64 for each row, and the mean of it.
    /// - Parameters:
    ///   - from: Where brightness begins, and `most` how many pixels of that there are.
    static func gather(_ p: RawSpan, _ from: Int, _ line: Int, _ most: SIMD2<Int>, _ w: Int, _ h: Int, _ out: inout [Int16], _ mean: inout Int) {
        var sum = 0
        for y in 0..<h {
            let i = from &+ min(2 &* y, most.y &- 2) &* line
            for x in 0..<w {
                let k = i &+ min(2 &* x, most.x &- 2)
                @inline(__always) func one(_ i: Int) -> Int { Int(p.load(fromByteOffset: i &* 2, as: Int16.self)) }
                let v = (one(k) &+ one(k &+ 1) &+ one(k &+ line) &+ one(k &+ line &+ 1)) &* 2
                out[y &* 64 &+ x] = Int16(truncatingIfNeeded: v); sum &+= v
            }
        }
        mean = (sum &+ (w &* h) &>> 1) &>> (w &* h).trailingZeroBitCount
    }
    /// Adds to each pixel of a colour how much brighter it is there than on average.
    static func follow(_ s: RawSpan, _ mean: Int, _ factor: Int, _ w: Int, _ h: Int, _ bits: Int, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        for y in 0..<h {
            var x = 0
            while x < w {
                let v = (I(load(s, y &* 64 &+ x)) &- Int32(mean)) &* Int32(factor), sign = v &>> 31, a = (((v ^ sign) &- sign) &+ 32) &>> 6, i = at &+ y &* stride &+ x
                store(within(I(load(d.bytes, i)) &+ ((a ^ sign) &- sign), 1 &<< Int32(bits) &- 1), &d, i)
                x &+= 8
            }
        }
    }
}
