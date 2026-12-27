// Film/WideBlocks.swift
// Pixels that can be finer than eight bits, for films with blocks of up to 64 by 64.

import SIMDKit

/// Frequencies, or what comes from them, 32 to a row.
typealias Waves = InlineArray<1024, Int16>
/// Pixels from another picture before they are rounded, 64 to a row. They have 14 bits however fine the film is.
typealias Middle = InlineArray<512, SIMD8<Int16>>
/// What is around a block: the corner in the middle, what is at the left before it from below, and what is above behind it.
typealias Around = InlineArray<256, UInt16>

enum WideBlocks {
    typealias S = SIMD8<Int16>
    typealias I = SIMD8<Int32>
    typealias U = SIMD8<UInt16>

    @inline(__always) static func load(_ d: borrowing RawSpan, _ i: Int) -> S { d.load(fromByteOffset: i &* 2, as: S.self) }
    // In halves, since a whole vector isn't always converted at once.
    @inline(__always) static func wide(_ s: S) -> I { I(s) }
    @inline(__always) static func low(_ v: I) -> S { S(low: v) }
    /// The numbers that are there with as many bits as there are.
    @inline(__always) static func limited(_ v: I) -> S { S(clamping: v) }
    @inline(__always) static func within(_ v: S, _ most: Int16) -> S { v.limited(0, most) }
    @inline(__always) static func within(_ v: I, _ most: Int32) -> S { low(v.limited(most)) }
    /// Writes up to eight numbers.
    @inline(__always) static func store(_ v: S, _ d: inout MutableRawSpan, _ i: Int, _ n: Int) {
        if n >= 8 { d.storeBytes(of: v, toByteOffset: i &* 2, as: S.self) } else { storeFew(v, &d, i, n) }
    }
    // On its own, since compilers otherwise work with halves and quarters everywhere, only because they are needed here.
    @inline(never) private static func storeFew(_ v: S, _ d: inout MutableRawSpan, _ i: Int, _ n: Int) {
        if n & 4 != 0 { d.storeBytes(of: v.lowHalf, toByteOffset: i &* 2, as: SIMD4<Int16>.self) }
        if n & 2 != 0 { let h = n & 4 != 0 ? v.highHalf.lowHalf : v.lowHalf.lowHalf; d.storeBytes(of: h, toByteOffset: (i &+ n & 4) &* 2, as: SIMD2<Int16>.self) }
    }

    // MARK: - From other pictures

    static let bright: [InlineArray<8, Int16>] = [[0, 0, 0, 64, 0, 0, 0, 0], [-1, 4, -10, 58, 17, -5, 1, 0], [-1, 4, -11, 40, 40, -11, 4, -1], [0, 1, -5, 17, 58, -10, 4, -1]]
    static let color: [InlineArray<8, Int16>] = [[0, 64, 0, 0, 0, 0, 0, 0], [-2, 58, 10, -2, 0, 0, 0, 0], [-4, 54, 16, -2, 0, 0, 0, 0], [-6, 46, 28, -4, 0, 0, 0, 0], [-4, 36, 36, -4, 0, 0, 0, 0], [-4, 28, 46, -6, 0, 0, 0, 0], [-2, 16, 54, -4, 0, 0, 0, 0], [-2, 10, 58, -2, 0, 0, 0, 0]]

    /// Brings pixels from between those of another picture. They become the rows from `first` on.
    static func fetch(_ p: borrowing [UInt16], _ at: Int, _ stride: Int, _ fx: Int, _ fy: Int, _ w: Int, _ h: Int, _ bits: Int, isColor: Bool, _ first: Int, _ out: inout Middle) {
        if isColor { fetch(p.span.bytes, at, stride, fx, fy, w, h, bits, 4, color[fx], color[fy], first, &out) } else { fetch(p.span.bytes, at, stride, fx, fy, w, h, bits, 8, bright[fx], bright[fy], first, &out) }
    }
    @inline(__always) private static func fetch(_ d: RawSpan, _ at: Int, _ stride: Int, _ fx: Int, _ fy: Int, _ w: Int, _ h: Int, _ bits: Int, _ taps: Int, _ cx: InlineArray<8, Int16>, _ cy: InlineArray<8, Int16>, _ first: Int, _ out: inout Middle) {
        let n = (w &+ 7) &>> 3, before = taps / 2 &- 1
        if fx | fy == 0 {
            let up = Int16(14 &- bits)
            for r in 0..<h { for k in 0..<n { out[((r &+ first) &* 8 &+ k) & 511] = load(d, at &+ r &* stride &+ k &* 8) &<< up } }
            return
        }
        // Written out, since loops over four or eight factors stay loops.
        @inline(__always) func sum(_ c: InlineArray<8, Int16>, _ v: (Int) -> S) -> S {
            let a = v(0) &* c[0] &+ v(1) &* c[1] &+ (v(2) &* c[2] &+ v(3) &* c[3])
            return taps == 4 ? a : a &+ (v(4) &* c[4] &+ v(5) &* c[5] &+ (v(6) &* c[6] &+ v(7) &* c[7]))
        }
        @inline(__always) func wideSum(_ c: InlineArray<8, Int16>, _ v: (Int) -> S) -> I {
            let a = v(0).products(c[0]) &+ v(1).products(c[1]) &+ (v(2).products(c[2]) &+ v(3).products(c[3]))
            return taps == 4 ? a : a &+ (v(4).products(c[4]) &+ v(5).products(c[5]) &+ (v(6).products(c[6]) &+ v(7).products(c[7])))
        }
        /// With eight bits there is room for all of it in 16.
        @inline(__always) func narrow(_ i: Int, _ step: Int, _ c: InlineArray<8, Int16>) -> S {
            if step == 1 { let q = d.load(fromByteOffset: (i &- before) &* 2, as: SIMD16<Int16>.self); return sum(c) { q.eight(from: $0) } }
            return sum(c) { load(d, i &+ ($0 &- before) &* step) }
        }
        @inline(__always) func full(_ i: Int, _ step: Int, _ c: InlineArray<8, Int16>) -> S {
            low(wideSum(c) { load(d, i &+ ($0 &- before) &* step) } &>> Int32(bits &- 8))
        }
        if fx == 0 || fy == 0 {
            let step = fx == 0 ? stride : 1, c = fx == 0 ? cy : cx
            if bits == 8, step == 1 { for r in 0..<h { for k in 0..<n { out[((r &+ first) &* 8 &+ k) & 511] = narrow(at &+ r &* stride &+ k &* 8, 1, c) } } }
            else if bits == 8 { for r in 0..<h { for k in 0..<n { out[((r &+ first) &* 8 &+ k) & 511] = narrow(at &+ r &* stride &+ k &* 8, step, c) } } }
            else { for r in 0..<h { for k in 0..<n { out[((r &+ first) &* 8 &+ k) & 511] = full(at &+ r &* stride &+ k &* 8, step, c) } } }
            return
        }
        // Across first, eight columns at a time, then down.
        for k in 0..<n {
            var rows = InlineArray<128, S>(repeating: .zero)
            let from = at &+ k &* 8 &- before &* stride
            if bits == 8 { for r in 0..<h &+ taps &- 1 { rows[r & 127] = narrow(from &+ r &* stride, 1, cx) } }
            else { for r in 0..<h &+ taps &- 1 { rows[r & 127] = full(from &+ r &* stride, 1, cx) } }
            for r in 0..<h {
                out[((r &+ first) &* 8 &+ k) & 511] = low(wideSum(cy) { rows[(r &+ $0) & 127] } &>> 6)
            }
        }
    }
    /// Rounds pixels from one picture, or the mean of two, and writes them.
    static func put(_ a: inout Middle, _ b: inout Middle, isBoth: Bool, _ p: inout [UInt16], _ at: Int, _ stride: Int, _ w: Int, _ h: Int, _ bits: Int) {
        var m = p.mutableSpan
        var d = m.mutableBytes
        let most = Int16(1 << bits - 1), n = (w &+ 7) &>> 3
        if isBoth {
            let down = Int32(15 &- bits), half = Int32(1) &<< (down &- 1)
            for r in 0..<h { for k in 0..<n { let i = (r &* 8 &+ k) & 511; store(within((wide(a[i]) &+ wide(b[i]) &+ half) &>> down, Int32(most)), &d, at &+ r &* stride &+ k &* 8, w &- k &* 8) } }
        } else {
            let down = Int16(14 &- bits), half = Int16(1) &<< (down &- 1)
            for r in 0..<h { for k in 0..<n { let i = (r &* 8 &+ k) & 511; store(within((a[i] &+ half) &>> down, most), &d, at &+ r &* stride &+ k &* 8, w &- k &* 8) } }
        }
    }
    /// Takes pixels from another picture as they are. Its rows can be farther apart.
    static func copy(_ from: borrowing [UInt16], _ start: Int, _ rows: Int, _ p: inout [UInt16], _ at: Int, _ stride: Int, _ w: Int, _ h: Int) {
        let s = from.span.bytes
        var m = p.mutableSpan
        var d = m.mutableBytes
        for r in 0..<h { for k in 0..<(w &+ 7) &>> 3 { store(load(s, start &+ r &* rows &+ k &* 8), &d, at &+ r &* stride &+ k &* 8, w &- k &* 8) } }
    }
    /// The same where one is made lighter or darker.
    static func put(_ a: inout Middle, _ b: inout Middle, isBoth: Bool, _ x: Weight, _ y: Weight, _ shift: Int, _ p: inout [UInt16], _ at: Int, _ stride: Int, _ w: Int, _ h: Int, _ bits: Int) {
        var m = p.mutableSpan
        var d = m.mutableBytes
        let most = Int32(1 << bits - 1), s = Int32(shift &+ 14 &- bits), half: Int32 = s > 0 ? 1 &<< (s &- 1) : 0
        for r in 0..<h {
            for k in 0..<(w &+ 7) &>> 3 {
                let i = (r &* 8 &+ k) & 511
                let v = isBoth ? (wide(a[i]) &* x.factor &+ wide(b[i]) &* y.factor &+ ((x.offset &+ y.offset &+ 1) &<< s)) &>> (s &+ 1) : ((wide(a[i]) &* x.factor &+ half) &>> s) &+ x.offset
                store(within(v, most), &d, at &+ r &* stride &+ k &* 8, w &- k &* 8)
            }
        }
    }

    // MARK: - From around a block

    static let angles: [Int] = [0, 0, 32, 26, 21, 17, 13, 9, 5, 2, 0, -2, -5, -9, -13, -17, -21, -26, -32, -26, -21, -17, -13, -9, -5, -2, 0, 2, 5, 9, 13, 17, 21, 26, 32]
    static let steps: [Int] = [-4096, -1638, -910, -630, -482, -390, -315, -256, -315, -390, -482, -630, -910, -1638, -4096]

    /// Makes what is around a block softer, if its direction needs that.
    static func soften(_ e: inout Around, _ n: Int, _ mode: Int, isStrong: Bool, _ bits: Int) {
        if mode == 1 || n == 4 { return }
        let far = min(abs(mode - 26), abs(mode - 10))
        if far <= (n == 8 ? 7 : n == 16 ? 1 : 0) { return }
        let c = 128, a = Int(e[c - 2 * n]), b = Int(e[c]), d = Int(e[c + 2 * n])
        if isStrong, n == 32, abs(a + b - 2 * Int(e[c - 32])) < 1 << (bits - 5), abs(d + b - 2 * Int(e[c + 32])) < 1 << (bits - 5) {
            for i in 1..<64 { e[(c &- i) & 255] = UInt16(truncatingIfNeeded: ((64 &- i) &* b &+ i &* a &+ 32) &>> 6); e[(c &+ i) & 255] = UInt16(truncatingIfNeeded: ((64 &- i) &* b &+ i &* d &+ 32) &>> 6) }
            return
        }
        var last = e[(c &- 2 &* n) & 255]
        for i in c &- 2 &* n &+ 1..<c &+ 2 &* n { let v = e[i & 255]; e[i & 255] = (last &+ 2 &* v &+ e[(i &+ 1) & 255] &+ 2) &>> 2; last = v }
    }
    /// A guess in one of 35 directions, of which the first is a slope and the second the mean.
    static func guess(_ e: inout Around, _ n: Int, _ mode: Int, isColor: Bool, _ bits: Int, _ p: inout [UInt16], _ at: Int, _ stride: Int) {
        var m = p.mutableSpan
        let c = 128, log = Int32(n.trailingZeroBitCount)
        if mode == 0 {
            let right = Int32(e[(c &+ n &+ 1) & 255]), below = Int32(e[(c &- n &- 1) & 255])
            for y in 0..<n {
                let left = Int32(e[(c &- 1 &- y) & 255]), down = Int32(n &- 1 &- y), up = Int32(y &+ 1)
                for x in 0..<n { m[at &+ y &* stride &+ x] = UInt16(truncatingIfNeeded: (Int32(n &- 1 &- x) &* left &+ Int32(x &+ 1) &* right &+ down &* Int32(e[(c &+ 1 &+ x) & 255]) &+ up &* below &+ Int32(n)) &>> (log &+ 1)) }
            }
            return
        }
        if mode == 1 {
            var s = Int32(n)
            for i in 1...n { s &+= Int32(e[(c &+ i) & 255]) &+ Int32(e[(c &- i) & 255]) }
            let v = s &>> (log &+ 1)
            for y in 0..<n { for x in 0..<n { m[at &+ y &* stride &+ x] = UInt16(truncatingIfNeeded: v) } }
            if isColor || n == 32 { return }
            m[at] = UInt16(truncatingIfNeeded: (Int32(e[(c &- 1) & 255]) &+ 2 &* v &+ Int32(e[(c &+ 1) & 255]) &+ 2) &>> 2)
            for i in 1..<n {
                m[at &+ i] = UInt16(truncatingIfNeeded: (Int32(e[(c &+ 1 &+ i) & 255]) &+ 3 &* v &+ 2) &>> 2)
                m[at &+ i &* stride] = UInt16(truncatingIfNeeded: (Int32(e[(c &- 1 &- i) & 255]) &+ 3 &* v &+ 2) &>> 2)
            }
            return
        }
        // All in one line, and from there along the direction. What goes across is made as if it went down, and turned.
        let isDown = mode >= 18, angle = angles[mode], side = isDown ? 1 : -1
        var line = Around(repeating: 0)
        for i in 0...n { line[(c &+ i) & 255] = e[(c &+ side &* i) & 255] }
        if angle < 0 {
            let end = (n &* angle) &>> 5, step = steps[mode &- 11]
            if end < -1 { for i in end..<0 { line[(c &+ i) & 255] = e[(c &- side &* ((i &* step &+ 128) &>> 8)) & 255] } }
        } else { for i in n &+ 1...2 &* n { line[(c &+ i) & 255] = e[(c &+ side &* i) & 255] } }
        var d = m.mutableBytes
        if isDown {
            for y in 0..<n {
                let i = ((y &+ 1) &* angle) &>> 5, f = Int16(((y &+ 1) &* angle) & 31)
                for k in 0..<(n &+ 7) &>> 3 { store(slant(line, c &+ i &+ 1 &+ k &* 8, f), &d, at &+ y &* stride &+ k &* 8, n &- k &* 8) }
            }
            if mode == 26, !isColor, n < 32 {
                let top = Int(e[(c &+ 1) & 255]), corner = Int(e[c]), most = 1 << bits - 1
                for y in 0..<n { d.storeBytes(of: UInt16(truncatingIfNeeded: min(max(top &+ (Int(e[(c &- 1 &- y) & 255]) &- corner) &>> 1, 0), most)), toByteOffset: (at &+ y &* stride) &* 2, as: UInt16.self) }
            }
            return
        }
        for x in eighths(n) {
            var a = Eight(repeating: .zero)
            for k in 0..<min(n, 8) { let i = ((x &+ k &+ 1) &* angle) &>> 5, f = Int16(((x &+ k &+ 1) &* angle) & 31); a[k & 7] = slant(line, c &+ i &+ 1, f) }
            for y in eighths(n) {
                if y > 0 { for k in 0..<8 { let i = ((x &+ k &+ 1) &* angle) &>> 5, f = Int16(((x &+ k &+ 1) &* angle) & 31); a[k] = slant(line, c &+ i &+ 1 &+ y, f) } }
                Blocks.turn8(&a)
                for r in 0..<min(n, 8) { store(a[r & 7], &d, at &+ (y &+ r) &* stride &+ x, n) }
            }
        }
        if mode == 10, !isColor, n < 32 {
            let left = Int(e[(c &- 1) & 255]), corner = Int(e[c]), most = 1 << bits - 1
            for x in 0..<n { d.storeBytes(of: UInt16(truncatingIfNeeded: min(max(left &+ (Int(e[(c &+ 1 &+ x) & 255]) &- corner) &>> 1, 0), most)), toByteOffset: (at &+ x) &* 2, as: UInt16.self) }
        }
    }
    typealias Eight = InlineArray<8, S>
    @inline(__always) private static func eighths(_ n: Int) -> StrideTo<Int> { stride(from: 0, to: n, by: 8) }
    /// Eight pixels between those of a line, by 32nds.
    @inline(__always) private static func slant(_ line: borrowing Around, _ i: Int, _ f: Int16) -> S {
        let d = line.span.bytes, a = load(d, i)
        return f == 0 ? a : (a &* (32 &- f) &+ load(d, i &+ 1) &* f &+ 16) &>> 5
    }

    // MARK: - What is added

    /// The numbers of the largest transform, of which the smaller ones have every other.
    static let waves: [Int32] = {
        let c: [Int32] = [64, 90, 90, 90, 89, 88, 87, 85, 83, 82, 80, 78, 75, 73, 70, 67, 64, 61, 57, 54, 50, 46, 43, 38, 36, 31, 25, 22, 18, 13, 9, 4, 0]
        return (0..<1024).map { let k = ($0 / 32 * (2 * ($0 % 32) + 1)) % 128, i = k > 64 ? 128 - k : k; return i > 32 ? -c[64 - i] : c[i] }
    }()

    /// One direction of a transform, for eight rows or columns at once.
    /// - Parameter last: The last number that isn't 0.
    @inline(__always) private static func wave(_ n: Int, _ last: Int, _ t: borrowing Span<Int32>, _ out: inout InlineArray<32, I>, _ load: (Int) -> S) {
        let q = n &>> 2, a = wide(load(0)) &* 64
        var o0 = I.zero, o1 = I.zero, e0 = a, e1 = a
        if last >= q { let s = wide(load(q)); o0 = s &* 83; o1 = s &* 36 }
        if last >= 2 &* q { let s = wide(load(2 &* q)) &* 64; e0 &+= s; e1 &-= s }
        if last >= 3 &* q { let s = wide(load(3 &* q)); o0 &+= s &* 36; o1 &-= s &* 83 }
        out[0] = e0 &+ o0; out[1] = e1 &+ o1; out[2] = e1 &- o1; out[3] = e0 &- o0
        var m = 8
        while m <= n {
            let step = n / m, row = 32 / m, half = m / 2
            // From the middle outwards, so that nothing is overwritten that is needed.
            var odd = InlineArray<16, I>(repeating: .zero), j = 1
            while j < m, j &* step <= last {
                let s = wide(load(j &* step))
                for k in 0..<half { odd[k & 15] &+= s &* t[j &* row &* 32 &+ k] }
                j &+= 2
            }
            for k in 0..<half { let e = out[k & 31]; out[k & 31] = e &+ odd[k & 15]; odd[k & 15] = e &- odd[k & 15] }
            for k in 0..<half { out[(m &- 1 &- k) & 31] = odd[k & 15] }
            m &*= 2
        }
    }
    /// Adds frequencies to pixels, and forgets them.
    /// - Parameters:
    ///   - log: How large the block is, as a power of 2.
    ///   - lastX: The last column that isn't all 0, and `lastY` the last row.
    ///   - isSine: Whether it is a small block of brightness that was guessed from around it, which has a transform of its own.
    static func add(_ c: inout Waves, _ log: Int, _ lastX: Int, _ lastY: Int, isSine: Bool, _ bits: Int, _ p: inout [UInt16], _ at: Int, _ stride: Int) {
        let n = 1 << log, down = Int32(20 &- bits), half = Int32(1) &<< (down &- 1), most = Int16(1 << bits - 1)
        var m = p.mutableSpan
        var d = m.mutableBytes
        if lastX | lastY == 0, !isSine {
            let v = Int16(truncatingIfNeeded: (((Int32(c[0]) &* 64 &+ 64) &>> 7) &* 64 &+ half) &>> down)
            c[0] = 0
            for y in 0..<n { for x in Swift.stride(from: 0, to: n, by: 8) { let i = at &+ y &* stride &+ x; if n == 4 { let a = S(lowHalf: d.bytes.load(fromByteOffset: i &* 2, as: SIMD4<Int16>.self), highHalf: .zero); store(within(a &+ v, most), &d, i, 4) } else { store(within(load(d.bytes, i) &+ v, most), &d, i, 8) } } }
            return
        }
        let t = waves.span
        var middle = Waves(repeating: 0), out = InlineArray<32, I>(repeating: .zero)
        for x in Swift.stride(from: 0, through: lastX, by: 8) {
            do {
                let s = c.span.bytes
                if isSine { sine(&out) { load(s, $0 &* 32) } } else { wave(n, lastY, t, &out) { load(s, $0 &* 32 &+ x) } }
            }
            var mm = middle.mutableSpan
            var md = mm.mutableBytes
            for y in Swift.stride(from: 0, to: n, by: 8) {
                var a = Eight(repeating: .zero)
                for k in 0..<min(8, n) { a[k] = limited((out[(y &+ k) & 31] &+ 64) &>> 7) }
                Blocks.turn8(&a)
                for k in 0..<min(8, n) { md.storeBytes(of: a[k], toByteOffset: ((x &+ k) &* 32 &+ y) &* 2, as: S.self) }
            }
        }
        for y in 0...lastY { for x in 0...lastX { c[(y &* 32 &+ x) & 1023] = 0 } }
        let s = middle.span.bytes
        for y in Swift.stride(from: 0, to: n, by: 8) {
            if isSine { sine(&out) { load(s, $0 &* 32) } } else { wave(n, lastX, t, &out) { load(s, $0 &* 32 &+ y) } }
            for x in Swift.stride(from: 0, to: n, by: 8) {
                var a = Eight(repeating: .zero)
                for k in 0..<min(8, n) { a[k] = low((out[(x &+ k) & 31] &+ half) &>> down) }
                Blocks.turn8(&a)
                for k in 0..<min(8, n) {
                    let i = at &+ (y &+ k) &* stride &+ x
                    if n == 4 { store(within(S(lowHalf: d.bytes.load(fromByteOffset: i &* 2, as: SIMD4<Int16>.self), highHalf: .zero) &+ a[k], most), &d, i, 4) } else { store(within(load(d.bytes, i) &+ a[k], most), &d, i, 8) }
                }
            }
        }
    }
    @inline(__always) private static func sine(_ out: inout InlineArray<32, I>, _ load: (Int) -> S) {
        let a = wide(load(0)), b = wide(load(1)), c = wide(load(2)), d = wide(load(3))
        out[0] = a &* 29 &+ b &* 74 &+ c &* 84 &+ d &* 55
        out[1] = a &* 55 &+ b &* 74 &- c &* 29 &- d &* 84
        out[2] = (a &- c &+ d) &* 74
        out[3] = a &* 84 &- b &* 74 &+ c &* 55 &- d &* 29
    }
    /// Adds numbers that aren't frequencies.
    /// - Parameter isExact: Whether they are differences between pixels as they are.
    static func addPlain(_ c: inout Waves, _ log: Int, isExact: Bool, _ bits: Int, _ p: inout [UInt16], _ at: Int, _ stride: Int) {
        let n = 1 << log, most = Int32(1 << bits - 1), down = Int32(20 - bits)
        for y in 0..<n {
            for x in 0..<n {
                let v = Int32(c[(y &* 32 &+ x) & 1023]), i = at &+ y &* stride &+ x
                if v == 0 { continue }
                c[(y &* 32 &+ x) & 1023] = 0
                p[i] = UInt16(truncatingIfNeeded: min(max(Int32(p[i]) &+ (isExact ? v : (v &* 128 &+ 1 &<< (down &- 1)) &>> down), 0), most))
            }
        }
    }
}
