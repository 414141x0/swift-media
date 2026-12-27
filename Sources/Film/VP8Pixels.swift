// Film/VP8Pixels.swift
// The numbers of VP8 and what becomes of them.

extension LikelyBits {
    /// Reads the numbers of a block. Returns up to where there are any.
    @inline(__always) @_lifetime(self: copy self)
    mutating func numbers(_ odds: Span<UInt8>, _ kind: Int, _ near: Int, _ steps: SIMD2<Int32>, _ first: Int, _ out: inout MutableSpan<Int16>, _ to: Int) -> Int {
        // A copy, which stays in registers.
        var b = self
        defer { at = b.at; value = b.value; range = b.range; count = b.count }
        let bands: InlineArray<17, UInt8> = [0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7, 0], order: InlineArray<16, UInt8> = [0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15]
        // The first eight odds of a place in one number.
        let all = odds.bytes, base = kind &* 264
        @inline(__always) func load(_ n: Int, _ near: Int) -> UInt64 { all.load(fromByteOffset: base &+ Int(bands[n]) &* 33 &+ near &* 11, as: UInt64.self, .littleEndian) }
        var n = first, near = near, p = load(n, near)
        if b.count < 32 { b.fill() }
        while n < 16 {
            var s = b.split(p & 255)
            if b.isAbove(s) { b.takeUpper(s) } else { b.takeLower(s); return n }
            while true {
                s = b.split(p &>> 8 & 255)
                if b.isAbove(s) { b.takeUpper(s); break }
                b.takeLower(s)
                n &+= 1
                if n == 16 { return 16 }
                near = 0; p = load(n, 0)
                if b.count < 32 { b.fill() }
            }
            let here = n, step = here > 0 ? steps.y : steps.x
            n &+= 1
            s = b.split(p &>> 16 & 255)
            if b.isAbove(s) {
                b.takeUpper(s)
                if b.count < 32 { b.fill() }
                let v: Int32
                if !b.ready(p &>> 24 & 255) {
                    v = !b.ready(p &>> 32 & 255) ? 2 : b.ready(p &>> 40 & 255) ? 4 : 3
                } else { v = b.large(p, odds, base &+ Int(bands[here]) &* 33 &+ near &* 11) }
                if b.count < 32 { b.fill() }
                near = 2; p = load(n, 2)
                out[to &+ Int(order[here])] = Int16(truncatingIfNeeded: b.signed(v) &* step)
            } else {
                b.takeLower(s)
                near = 1; p = load(n, 1)
                out[to &+ Int(order[here])] = Int16(truncatingIfNeeded: b.signed(1) &* step)
                if b.count < 32 { b.fill() }
            }
        }
        return 16
    }
    /// A number from 5 on.
    @inline(__always) @_lifetime(self: copy self)
    private mutating func large(_ p: UInt64, _ odds: Span<UInt8>, _ place: Int) -> Int32 {
        if !ready(p &>> 48 & 255) {
            if !next(UInt8(truncatingIfNeeded: p &>> 56)) { return next(159) ? 6 : 5 }
            return 7 &+ (next(165) ? 2 : 0) &+ (next(145) ? 1 : 0)
        }
        let more: InlineArray<48, UInt8> = [173, 148, 140, 0, 0, 0, 0, 0, 0, 0, 0, 0, 176, 155, 140, 135, 0, 0, 0, 0, 0, 0, 0, 0, 180, 157, 141, 134, 130, 0, 0, 0, 0, 0, 0, 0, 254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129, 0]
        let high = bit(odds[place &+ 8]), size = high &* 2 &+ bit(odds[place &+ 9 &+ high])
        var k = size &* 12, v: Int32 = 0
        while more[k] > 0 { v = v &* 2 &+ Int32(bit(more[k])); k &+= 1 }
        return v &+ 3 &+ 8 &<< Int32(size)
    }
}

enum VP8Pixels {
    /// Pixels from between those at `at`: first across, then down, each time made of up to six and rounded.
    static func fetch(_ d: RawSpan, _ at: Int, _ stride: Int, _ cx: SIMD8<Int16>, _ cy: SIMD8<Int16>, _ isAcross: Bool, _ isDown: Bool, _ n: Int, _ out: inout Rows) {
        typealias B = SIMD16<UInt8>
        // So that all sums fit, half of the largest one is taken away until the end.
        @inline(__always) func mix(_ a: B, _ b: B, _ c: B, _ d: B, _ e: B, _ f: B, _ t: SIMD8<Int16>) -> B {
            let s = Blocks.wide(a) &* t[0] &+ Blocks.wide(b) &* t[1] &+ Blocks.wide(c) &* t[2] &+ Blocks.wide(d) &* t[3] &+ Blocks.wide(e) &* t[4] &+ Blocks.wide(f) &* t[5]
            return Blocks.narrow((s &+ (64 - 16384)) &>> 7 &+ 128)
        }
        @inline(__always) func load(_ i: Int) -> B { Blocks.load(d, i) }
        if !isAcross, !isDown { for r in 0..<n { out[r & 15] = load(at &+ r &* stride) }; return }
        if !isAcross { for r in 0..<n { let i = at &+ r &* stride; out[r & 15] = mix(load(i &- 2 &* stride), load(i &- stride), load(i), load(i &+ stride), load(i &+ 2 &* stride), load(i &+ 3 &* stride), cy) }; return }
        @inline(__always) func across(_ i: Int) -> B { mix(load(i &- 2), load(i &- 1), load(i), load(i &+ 1), load(i &+ 2), load(i &+ 3), cx) }
        if !isDown { for r in 0..<n { out[r & 15] = across(at &+ r &* stride) }; return }
        var rows = InlineArray<32, B>(repeating: .zero)
        for r in 0..<n &+ 5 { rows[r & 31] = across(at &+ (r &- 2) &* stride) }
        for r in 0..<n { out[r & 15] = mix(rows[r & 31], rows[(r &+ 1) & 31], rows[(r &+ 2) & 31], rows[(r &+ 3) & 31], rows[(r &+ 4) & 31], rows[(r &+ 5) & 31], cy) }
    }

    /// From what the averages were written as to the averages themselves, each at its block.
    static func averages(_ n: inout MutableSpan<Int16>, _ at: Int) {
        var r = InlineArray<4, SIMD4<Int32>>(repeating: .zero)
        for y in 0..<4 { for x in 0..<4 { r[y][x] = Int32(n[at &+ 384 &+ y &* 4 &+ x]); n[at &+ 384 &+ y &* 4 &+ x] = 0 } }
        for round in 0..<2 {
            let a = r[0] &+ r[3], b = r[1] &+ r[2], c = r[1] &- r[2], d = r[0] &- r[3]
            r = turned([a &+ b, d &+ c, a &- b, d &- c])
            if round == 0 { r[0] &+= 3 }
        }
        for y in 0..<4 { for x in 0..<4 { n[at &+ (y &* 4 &+ x) &* 16] = Int16(truncatingIfNeeded: r[y][x] &>> 3) } }
    }
    @inline(__always) static func turned(_ r: InlineArray<4, SIMD4<Int32>>) -> InlineArray<4, SIMD4<Int32>> {
        [SIMD4(r[0].x, r[1].x, r[2].x, r[3].x), SIMD4(r[0].y, r[1].y, r[2].y, r[3].y), SIMD4(r[0].z, r[1].z, r[2].z, r[3].z), SIMD4(r[0].w, r[1].w, r[2].w, r[3].w)]
    }

    /// Adds the differences of a block, and clears its numbers.
    @inline(__always)
    static func add(_ n: inout MutableSpan<Int16>, _ from: Int, _ end: UInt8, _ to: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        if end == 0 { return }
        var r = InlineArray<4, SIMD4<Int32>>(repeating: .zero)
        if end == 1 { r = InlineArray(repeating: SIMD4(repeating: (Int32(n[from]) &+ 4) &>> 3)); n[from] = 0 } else {
            do {
                var bytes = n.mutableBytes
                for y in 0..<4 {
                    let v = bytes.bytes.load(fromByteOffset: (from &+ y &* 4) &* 2, as: SIMD4<Int16>.self)
                    r[y] = SIMD4(Int32(v.x), Int32(v.y), Int32(v.z), Int32(v.w))
                }
                bytes.storeBytes(of: .zero, toByteOffset: from &* 2, as: SIMD16<Int16>.self)
            }
            for round in 0..<2 {
                let a = r[0] &+ r[2], b = r[0] &- r[2]
                let c = (r[1] &* 35468) &>> 16 &- (r[3] &* 20091) &>> 16 &- r[3], d = (r[1] &* 20091) &>> 16 &+ r[1] &+ (r[3] &* 35468) &>> 16
                r = turned([a &+ d, b &+ c, b &- c, a &- d])
                if round == 0 { r[0] &+= 4 }
            }
            for y in 0..<4 { r[y] = r[y] &>> 3 }
        }
        for y in 0..<4 {
            let o = at &+ y &* stride, p = to.bytes.load(fromByteOffset: o, as: SIMD4<UInt8>.self)
            to.storeBytes(of: bytes(SIMD4(Int32(p.x), Int32(p.y), Int32(p.z), Int32(p.w)) &+ r[y]), toByteOffset: o, as: SIMD4<UInt8>.self)
        }
    }
    @inline(__always) static func bytes(_ v: SIMD4<Int32>) -> SIMD4<UInt8> {
        let low = v & ~(v &>> 31), all = low | (255 &- low) &>> 31
        return SIMD4(UInt8(truncatingIfNeeded: all.x), UInt8(truncatingIfNeeded: all.y), UInt8(truncatingIfNeeded: all.z), UInt8(truncatingIfNeeded: all.w))
    }

    /// Fills a square of 16 or 8 pixels.
    /// - Parameter above: The row above, with one pixel more to the left.
    static func fill(_ to: inout MutableRawSpan, _ at: Int, _ stride: Int, _ size: Int, _ mode: Int, _ above: Span<UInt8>, _ x: Int, _ row: Int) {
        let from = x &* size &+ 1
        @inline(__always) func left(_ y: Int, _ to: borrowing MutableRawSpan) -> Int32 { Int32(to.bytes.load(fromByteOffset: at &+ y &* stride &- 1, as: UInt8.self)) }
        @inline(__always) func put(_ v: SIMD8<UInt8>, _ y: Int, _ to: inout MutableRawSpan) { for k in Swift.stride(from: 0, to: size, by: 8) { to.storeBytes(of: v, toByteOffset: at &+ y &* stride &+ k, as: SIMD8<UInt8>.self) } }
        switch mode {
        case 0:
            var sum: Int32 = 0, n: Int32 = 0
            if row > 0 { for k in 0..<size { sum &+= Int32(above[from &+ k]) }; n &+= Int32(size) }
            if x > 0 { for k in 0..<size { sum &+= left(k, to) }; n &+= Int32(size) }
            let v = n == 0 ? 128 : (sum &+ n / 2) / n
            for y in 0..<size { put(SIMD8(repeating: UInt8(truncatingIfNeeded: v)), y, &to) }
        case 1:
            let corner = Int32(above[from &- 1]), bytes = above.bytes
            for y in 0..<size {
                let d = SIMD8<Int16>(repeating: Int16(truncatingIfNeeded: left(y, to) &- corner))
                for k in Swift.stride(from: 0, to: size, by: 8) {
                    let v = SIMD8<Int16>(bytes.load(fromByteOffset: from &+ k, as: SIMD8<UInt8>.self)) &+ d
                    to.storeBytes(of: SIMD8<UInt8>(low: v.limited), toByteOffset: at &+ y &* stride &+ k, as: SIMD8<UInt8>.self)
                }
            }
        case 2: for y in 0..<size { for k in Swift.stride(from: 0, to: size, by: 8) { to.storeBytes(of: above.bytes.load(fromByteOffset: from &+ k, as: SIMD8<UInt8>.self), toByteOffset: at &+ y &* stride &+ k, as: SIMD8<UInt8>.self) } }
        default: for y in 0..<size { put(SIMD8(repeating: UInt8(truncatingIfNeeded: left(y, to))), y, &to) }
        }
    }

    /// Fills a small block from the thirteen pixels around it.
    static func fill(_ to: inout MutableRawSpan, _ at: Int, _ stride: Int, _ mode: Int, _ e: InlineArray<16, Int32>) {
        // The averages of two and of three neighbours, by the first of them.
        @inline(__always) func two(_ i: Int) -> UInt32 { UInt32(bitPattern: (e[i] &+ e[i &+ 1] &+ 1) &>> 1) }
        @inline(__always) func three(_ i: Int) -> UInt32 { UInt32(bitPattern: (e[i] &+ e[i &+ 1] &* 2 &+ e[i &+ 2] &+ 2) &>> 2) }
        @inline(__always) func put(_ y: Int, _ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32, _ to: inout MutableRawSpan) {
            to.storeBytes(of: a | b &<< 8 | c &<< 16 | d &<< 24, toByteOffset: at &+ y &* stride, as: UInt32.self, .littleEndian)
        }
        // The last of them counts twice where there is no other.
        let bottom = UInt32(bitPattern: (e[1] &+ e[0] &* 3 &+ 2) &>> 2), end = UInt32(bitPattern: (e[11] &+ e[12] &* 3 &+ 2) &>> 2)
        switch mode {
        case 0:
            var sum: Int32 = 4
            for k in 0..<4 { sum &+= e[k] &+ e[5 &+ k] }
            let v = UInt32(bitPattern: sum &>> 3)
            for y in 0..<4 { put(y, v, v, v, v, &to) }
        case 1:
            for y in 0..<4 {
                let v = bytes(SIMD4(e[5], e[6], e[7], e[8]) &+ (e[3 &- y] &- e[4]))
                to.storeBytes(of: v, toByteOffset: at &+ y &* stride, as: SIMD4<UInt8>.self)
            }
        case 2: for y in 0..<4 { put(y, three(4), three(5), three(6), three(7), &to) }
        case 3: for y in 0..<4 { let v = y == 3 ? bottom : three(2 &- y); put(y, v, v, v, v, &to) }
        case 4: for y in 0..<4 { put(y, three(5 &+ y), three(6 &+ y), three(7 &+ y), y == 3 ? end : three(8 &+ y), &to) }
        case 5: for y in 0..<4 { put(y, three(3 &- y), three(4 &- y), three(5 &- y), three(6 &- y), &to) }
        case 6:
            put(0, two(4), two(5), two(6), two(7), &to); put(1, three(3), three(4), three(5), three(6), &to)
            put(2, three(2), two(4), two(5), two(6), &to); put(3, three(1), three(3), three(4), three(5), &to)
        case 7:
            put(0, two(5), two(6), two(7), two(8), &to); put(1, three(5), three(6), three(7), three(8), &to)
            put(2, two(6), two(7), two(8), three(9), &to); put(3, three(6), three(7), three(8), three(10), &to)
        case 8:
            put(0, two(3), three(3), three(4), three(5), &to); put(1, two(2), three(2), two(3), three(3), &to)
            put(2, two(1), three(1), two(2), three(2), &to); put(3, two(0), three(0), two(1), three(1), &to)
        default:
            let l = UInt32(bitPattern: e[0])
            put(0, two(2), three(1), two(1), three(0), &to); put(1, two(1), three(0), two(0), bottom, &to)
            put(2, two(0), bottom, l, l, &to); put(3, l, l, l, l, &to)
        }
    }
}

/// Softens the edges of blocks where they can only have come from the large steps.
struct VP8Filter: Sendable {
    /// How large a step at an edge may be to be softened, and those near it, and what counts as a real one.
    var limit = 0, near: Int16 = 0, real: Int16 = 0, isInside: Bool
    init(level l: Int, sharpness: Int, isKey: Bool, isInside: Bool) {
        self.isInside = isInside
        if l == 0 { return }
        var n = l
        if sharpness > 0 { n = min(n &>> (sharpness > 4 ? 2 : 1), 9 &- sharpness) }
        n = max(n, 1)
        near = Int16(n); limit = 2 &* l &+ n; real = isKey ? l >= 40 ? 2 : l >= 15 ? 1 : 0 : l >= 40 ? 3 : l >= 20 ? 2 : l >= 15 ? 1 : 0
    }

    func apply(_ p: inout Planes, _ l: borrowing PictureLayout, _ x: Int, _ y: Int, isSimple: Bool) {
        let w = l.stride, at = l.start &+ (y &* w &+ x) &* 16, half = l.colorStart &+ (y &* w / 2 &+ x) &* 8, most = Int16(limit)
        do {
            var s = p.y.mutableSpan, b = s.mutableBytes
            // First across the edges that go down, then across the others.
            if x > 0 { for k in [0, 8] as InlineArray<2, Int> { acrossColumns(&b, at &+ k &* w, w, most &+ 4, isOuter: true, isSimple) } }
            if isInside { for e in [4, 8, 12] as InlineArray<3, Int> { for k in [0, 8] as InlineArray<2, Int> { acrossColumns(&b, at &+ k &* w &+ e, w, most, isOuter: false, isSimple) } } }
            if y > 0 { for k in [0, 8] as InlineArray<2, Int> { acrossRows(&b, at &+ k, w, most &+ 4, isOuter: true, isSimple) } }
            if isInside { for e in [4, 8, 12] as InlineArray<3, Int> { for k in [0, 8] as InlineArray<2, Int> { acrossRows(&b, at &+ e &* w &+ k, w, most, isOuter: false, isSimple) } } }
        }
        if isSimple { return }
        @inline(__always) func color(_ b: inout MutableRawSpan) {
            if x > 0 { acrossColumns(&b, half, w / 2, most &+ 4, isOuter: true, false) }
            if isInside { acrossColumns(&b, half &+ 4, w / 2, most, isOuter: false, false) }
            if y > 0 { acrossRows(&b, half, w / 2, most &+ 4, isOuter: true, false) }
            if isInside { acrossRows(&b, half &+ 2 &* w, w / 2, most, isOuter: false, false) }
        }
        do { var s = p.u.mutableSpan, b = s.mutableBytes; color(&b) }
        do { var s = p.v.mutableSpan, b = s.mutableBytes; color(&b) }
    }

    typealias Words = SIMD8<Int16>
    @inline(__always) private func acrossRows(_ b: inout MutableRawSpan, _ at: Int, _ w: Int, _ most: Int16, isOuter: Bool, _ isSimple: Bool) {
        var r = InlineArray<8, Words>(repeating: .zero)
        for k in 0..<8 { r[k] = Words(b.bytes.load(fromByteOffset: at &+ (k &- 4) &* w, as: SIMD8<UInt8>.self)) }
        soften(&r, most, isOuter: isOuter, isSimple)
        for k in 1..<7 { b.storeBytes(of: SIMD8<UInt8>(low: r[k]), toByteOffset: at &+ (k &- 4) &* w, as: SIMD8<UInt8>.self) }
    }
    @inline(__always) private func acrossColumns(_ b: inout MutableRawSpan, _ at: Int, _ w: Int, _ most: Int16, isOuter: Bool, _ isSimple: Bool) {
        var r = InlineArray<8, Words>(repeating: .zero)
        for k in 0..<8 { r[k] = Words(b.bytes.load(fromByteOffset: at &+ k &* w &- 4, as: SIMD8<UInt8>.self)) }
        r.transpose()
        soften(&r, most, isOuter: isOuter, isSimple)
        r.transpose()
        for k in 0..<8 { b.storeBytes(of: SIMD8<UInt8>(low: r[k]), toByteOffset: at &+ k &* w &- 4, as: SIMD8<UInt8>.self) }
    }

    /// Changes eight pixels on each side of an edge, which is in the middle of the eight lines.
    @inline(__always) private func soften(_ r: inout InlineArray<8, Words>, _ most: Int16, isOuter: Bool, _ isSimple: Bool) {
        let p2 = r[1], p1 = r[2], p0 = r[3], q0 = r[4], q1 = r[5], q2 = r[6]
        // All ones where something is more than something else.
        @inline(__always) func isMore(_ a: Words, _ b: Words) -> Words { (b &- a) &>> 15 }
        var skips = isMore((p0 &- q0).size &* 4 &+ (p1 &- q1).size, Words(repeating: 2 &* most &+ 1)), isReal = Words.zero
        if !isSimple {
            let near = Words(repeating: self.near), a = (p1 &- p0).size, b = (q1 &- q0).size
            skips |= isMore((r[0] &- p2).size, near) | isMore((p2 &- p1).size, near) | isMore(a, near) | isMore(b, near) | isMore((q2 &- q1).size, near) | isMore((r[7] &- q2).size, near)
            isReal = isMore(a, Words(repeating: real)) | isMore(b, Words(repeating: real))
        } else { isReal = Words(repeating: -1) }
        if skips == Words(repeating: -1) { return }
        let step = (q0 &- p0) &* 3, outer = (p1 &- q1).limitedSigned
        // Next to a real edge only two pixels change.
        let a = ((step &+ (isOuter ? outer : outer & isReal)).limitedSigned) & ~skips, one = a & isReal, up = (one &+ 4).limitedSigned &>> 3, down = (one &+ 3).limitedSigned &>> 3
        if isOuter {
            // Up to 27 × 128 fits.
            let rest = a & ~isReal, x = (rest &* 27 &+ 63) &>> 7, y = (rest &* 18 &+ 63) &>> 7, z = (rest &* 9 &+ 63) &>> 7
            r[1] = (p2 &+ z).limited; r[2] = (p1 &+ y).limited; r[3] = (p0 &+ down &+ x).limited
            r[4] = (q0 &- up &- x).limited; r[5] = (q1 &- y).limited; r[6] = (q2 &- z).limited
        } else {
            let up = (a &+ 4).limitedSigned &>> 3, down = (a &+ 3).limitedSigned &>> 3, half = ((up &+ 1) &>> 1) & ~isReal & ~skips
            r[2] = (p1 &+ half).limited; r[3] = (p0 &+ down).limited; r[4] = (q0 &- up).limited; r[5] = (q1 &- half).limited
        }
    }
}
