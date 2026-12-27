// Film/AV1Transforms.swift
// Differences of AV1 films, from how much there is of each wave.

/// Turns the numbers of a transform into differences between pixels, and adds those. Eight rows or columns are done at once.
struct AV1Transforms: ~Copyable {
    typealias V = SIMD8<Int32>
    /// What is worked on.
    private typealias Row = InlineArray<64, V>
    /// The numbers, eight rows at a time, and what became of them, eight columns at a time.
    private var numbers = [V](repeating: .zero, count: 8 * 64), room = [V](repeating: .zero, count: 8 * 64)
    /// Cosines for each 128th of half a circle, times 4096.
    private let cosines: InlineArray<256, Int32>

    init() {
        let quarter: InlineArray<65, Int32> = [
            4096, 4095, 4091, 4085, 4076, 4065, 4052, 4036, 4017, 3996, 3973, 3948, 3920, 3889, 3857, 3822, 3784, 3745, 3703, 3659, 3612, 3564,
            3513, 3461, 3406, 3349, 3290, 3229, 3166, 3102, 3035, 2967, 2896, 2824, 2751, 2675, 2598, 2520, 2440, 2359, 2276, 2191, 2106, 2019,
            1931, 1842, 1751, 1660, 1567, 1474, 1380, 1285, 1189, 1092, 995, 897, 799, 700, 601, 501, 401, 301, 201, 101, 0,
        ]
        cosines = InlineArray<256, Int32> { $0 <= 64 ? quarter[$0] : $0 <= 128 ? -quarter[128 - $0] : $0 <= 192 ? -quarter[$0 - 128] : quarter[256 - $0] }
    }

    /// Waves of one direction: usual ones, those that begin at zero, the same from the other end, and none at all.
    private enum Wave { case cosine, sine, turned, none }
    private static func waves(_ kind: Int) -> (across: Wave, down: Wave) {
        let across: InlineArray<16, Wave> = [.cosine, .cosine, .sine, .sine, .cosine, .turned, .turned, .turned, .sine, .none, .none, .cosine, .none, .sine, .none, .turned]
        let down: InlineArray<16, Wave> = [.cosine, .sine, .cosine, .sine, .turned, .cosine, .turned, .sine, .turned, .none, .cosine, .none, .sine, .none, .turned, .none]
        return (across[kind], down[kind])
    }

    /// Adds the differences of one transform.
    /// - Parameters:
    ///   - s: Has the numbers from `first` on, `count` of them, each with its place in the lowest ten bits.
    ///   - lw: How large it is, as a power of 2 from 4 pixels on.
    ///   - at: Where in `d` its first pixel is.
    mutating func add(_ s: Span<UInt32>, _ first: Int, _ count: Int, _ kind: Int, _ lw: Int, _ lh: Int, isLossless: Bool, _ bits: Int, _ d: inout MutableRawSpan, _ at: Int, _ stride: Int) {
        let w = 4 &<< lw, h = 4 &<< lh, isSlanted = abs(lw - lh) == 1, most = Int16(truncatingIfNeeded: 1 &<< bits &- 1)
        let shiftAcross = isLossless ? 0 : Self.shift(lw, lh)
        if count == 1, kind == 0, !isLossless, s[first] & 1023 == 0 {
            // All pixels change by the same.
            var v = Int32(bitPattern: s[first]) &>> 10
            if isSlanted { v = (v &* 2896 &+ 2048) &>> 12 }
            v = (v &* 2896 &+ 2048) &>> 12
            v = min(max((v &+ (1 &<< shiftAcross) &>> 1) &>> shiftAcross, -32768), 32767)
            v = ((v &* 2896 &+ 2048) &>> 12 &+ 8) &>> 4
            let add = SIMD8<Int16>(repeating: Int16(truncatingIfNeeded: v))
            for y in 0..<h { Self.add(add, w, &d, at &+ y &* stride, most) }
            return
        }
        let tw = lw &+ 2 > 5 ? 5 : lw &+ 2, (across, down) = Self.waves(kind)
        var rows = 0, sum: Int32 = 0
        do {
            var all = numbers.mutableSpan, m = all.mutableBytes
            for i in first..<first &+ count {
                let e = s[i], v = Int32(bitPattern: e) &>> 10, r = Int(e & 1023) &>> tw, c = Int(e & 1023) & (1 &<< tw &- 1)
                m.storeBytes(of: v, toByteOffset: ((r &>> 3) &* w &+ c) &* 32 &+ (r & 7) &* 4, as: Int32.self)
                sum &+= abs(v); rows = max(rows, r)
            }
        }
        // Most are so small that nothing can become too large on the way.
        let isSmall = sum &<< 2 < 1 &<< 15
        for g in 0...rows &>> 3 {
            var t = Row(repeating: .zero)
            for c in 0..<min(w, 32) { t[c] = numbers[g &* w &+ c]; numbers[g &* w &+ c] = .zero }
            if isSlanted { for c in 0..<min(w, 32) { t[c] = (t[c] &* 2896 &+ 2048) &>> 12 } }
            if isLossless { Self.lossless(&t, 2) } else { turn(&t, across, lw, isSmall ? 0 : bits &+ 8) }
            let half: Int32 = (1 &<< shiftAcross) &>> 1
            for c in 0..<w { t[c] = (t[c] &+ half) &>> shiftAcross }
            if !isSmall { let most: Int32 = 1 &<< (max(Int32(bits) &+ 6, 16) &- 1); for c in 0..<w { t[c] = Self.limited(t[c], most) } }
            for c in 0..<max(w &>> 3, 1) {
                var b: InlineArray<8, V> = [t[c &* 8], t[c &* 8 &+ 1], t[c &* 8 &+ 2], t[c &* 8 &+ 3], t[c &* 8 &+ 4], t[c &* 8 &+ 5], t[c &* 8 &+ 6], t[c &* 8 &+ 7]]
                Self.transpose(&b)
                for r in 0..<8 { room[c &* 64 &+ g &* 8 &+ r] = b[r] }
            }
        }
        let filled = (rows &>> 3 &+ 1) &* 8
        for c in 0..<max(w &>> 3, 1) {
            var t = Row(repeating: .zero)
            for r in 0..<min(filled, h) { t[r] = room[c &* 64 &+ r] }
            if isLossless { Self.lossless(&t, 0) } else { turn(&t, down, lh, isSmall ? 0 : max(bits &+ 6, 16)); for r in 0..<h { t[r] = (t[r] &+ 8) &>> 4 } }
            let isTurned = across == .turned, x = isTurned && w > 4 ? w &- 8 &- c &* 8 : c &* 8
            for r in 0..<h {
                var v = SIMD8<Int16>(low: t[down == .turned ? h &- 1 &- r : r])
                if isTurned { v = w > 4 ? SIMD8<Int16>(v[7], v[6], v[5], v[4], v[3], v[2], v[1], v[0]) : SIMD8<Int16>(v[3], v[2], v[1], v[0], 0, 0, 0, 0) }
                Self.add(v, w &- x, &d, at &+ r &* stride &+ x, most, isOne: true)
            }
        }
    }
    /// Adds the same to a row, or some differences to four or eight pixels.
    @inline(__always) private static func add(_ v: SIMD8<Int16>, _ w: Int, _ d: inout MutableRawSpan, _ at: Int, _ most: Int16, isOne: Bool = false) {
        if w == 4 {
            let p = d.bytes.load(fromByteOffset: at &* 2, as: SIMD4<Int16>.self), q = VP9Pixels.within(SIMD8(lowHalf: p, highHalf: .zero) &+ v, most)
            d.storeBytes(of: q.lowHalf, toByteOffset: at &* 2, as: SIMD4<Int16>.self)
            return
        }
        var x = 0
        repeat { VP9Pixels.store(VP9Pixels.within(VP9Pixels.load(d.bytes, at &+ x) &+ v, most), &d, at &+ x); x &+= 8 } while x < w && !isOne
    }
    /// How much smaller numbers become after the first direction.
    @inline(__always) private static func shift(_ lw: Int, _ lh: Int) -> Int32 {
        let n = lw + lh
        return n < 2 ? 0 : n == 2 || abs(lw - lh) == 1 ? 1 : 2
    }
    @inline(__always) private static func limited(_ v: V, _ most: Int32) -> V {
        let a = v &+ most, b = a & ~(a &>> 31), m = (2 &* most &- 1 &- b) &>> 31
        return (b & ~m | (2 &* most &- 1) & m) &- most
    }
    @inline(__always) private static func transpose(_ b: inout InlineArray<8, V>) {
        @inline(__always) func pairs(_ a: V, _ b: V) -> (V, V) { (V(a[0], b[0], a[1], b[1], a[2], b[2], a[3], b[3]), V(a[4], b[4], a[5], b[5], a[6], b[6], a[7], b[7])) }
        for _ in 0..<3 {
            let (a, e) = pairs(b[0], b[4]), (c, f) = pairs(b[1], b[5]), (g, k) = pairs(b[2], b[6]), (h, l) = pairs(b[3], b[7])
            b[0] = a; b[1] = e; b[2] = c; b[3] = f; b[4] = g; b[5] = k; b[6] = h; b[7] = l
        }
    }

    // MARK: - One direction

    /// - Parameter range: How many bits numbers may have on the way, or 0 if they can't have more.
    @inline(__always) private mutating func turn(_ t: inout Row, _ wave: Wave, _ log: Int, _ range: Int) {
        let most: Int32 = range > 0 ? 1 &<< (Int32(truncatingIfNeeded: range) &- 1) : 0
        switch wave {
        case .cosine: switch log {
            case 0: cosine4(&t, most)
            case 1: cosine8(&t, most)
            case 2: cosine16(&t, most)
            case 3: cosine32(&t, most)
            default: cosine64(&t, most)
            }
        case .none: switch log {
            case 0: for i in 0..<4 { t[i] = (t[i] &* 5793 &+ 2048) &>> 12 }
            case 1: for i in 0..<8 { t[i] = t[i] &* 2 }
            case 2: for i in 0..<16 { t[i] = (t[i] &* 11586 &+ 2048) &>> 12 }
            default: for i in 0..<32 { t[i] = t[i] &* 4 }
            }
        default: switch log {
            case 0: Self.sine4(&t)
            case 1: sine8(&t, most)
            default: sine16(&t, most)
            }
        }
    }
    private mutating func cosine4(_ t: inout Row, _ most: Int32) { if most > 0 { cosine(2, &t, most) } else { cosine(2, &t, 0) } }
    private mutating func cosine8(_ t: inout Row, _ most: Int32) { if most > 0 { cosine(3, &t, most) } else { cosine(3, &t, 0) } }
    private mutating func cosine16(_ t: inout Row, _ most: Int32) { if most > 0 { cosine(4, &t, most) } else { cosine(4, &t, 0) } }
    private mutating func cosine32(_ t: inout Row, _ most: Int32) { if most > 0 { cosine(5, &t, most) } else { cosine(5, &t, 0) } }
    private mutating func cosine64(_ t: inout Row, _ most: Int32) { if most > 0 { cosine(6, &t, most) } else { cosine(6, &t, 0) } }
    private mutating func sine8(_ t: inout Row, _ most: Int32) { if most > 0 { sine(3, &t, most) } else { sine(3, &t, 0) } }
    private mutating func sine16(_ t: inout Row, _ most: Int32) { if most > 0 { sine(4, &t, most) } else { sine(4, &t, 0) } }

    /// Turns two numbers by an angle.
    @inline(__always) private mutating func b(_ t: inout Row, _ i: Int, _ k: Int, _ angle: Int) {
        let c = cosines[angle & 255], s = cosines[(angle &- 64) & 255], x = t[i], y = t[k]
        t[i] = (x &* c &- y &* s &+ 2048) &>> 12; t[k] = (x &* s &+ y &* c &+ 2048) &>> 12
    }
    /// The same, and then exchanges them.
    @inline(__always) private mutating func f(_ t: inout Row, _ i: Int, _ k: Int, _ angle: Int) {
        let c = cosines[angle & 255], s = cosines[(angle &- 64) & 255], x = t[i], y = t[k]
        t[k] = (x &* c &- y &* s &+ 2048) &>> 12; t[i] = (x &* s &+ y &* c &+ 2048) &>> 12
    }
    /// Sum and difference.
    @inline(__always) private mutating func h(_ t: inout Row, _ i: Int, _ k: Int, _ most: Int32) {
        let x = t[i], y = t[k]
        if most == 0 { t[i] = x &+ y; t[k] = x &- y } else { t[i] = Self.limited(x &+ y, most); t[k] = Self.limited(x &- y, most) }
    }
    @inline(__always) private mutating func h(_ t: inout Row, _ i: Int, _ k: Int, turned: Int, _ most: Int32) { if turned == 1 { h(&t, k, i, most) } else { h(&t, i, k, most) } }
    /// The bits of a number from the other end.
    @inline(__always) private static func turned(_ n: Int, _ v: Int) -> Int {
        var r = 0
        for i in 0..<n { r |= (v &>> i & 1) &<< (n &- 1 &- i) }
        return r
    }

    /// The steps are those of the specification.
    /// - Parameter n: Is known where this is used, so that only the steps that are needed are left, one after the other.
    @inline(__always) private mutating func cosine(_ n: Int, _ t: inout Row, _ most: Int32) {
        for i in 0..<1 &<< n { let k = Self.turned(n, i); if k > i { let v = t[i]; t[i] = t[k]; t[k] = v } }
        if n == 6 { for i in 0..<16 { b(&t, 32 &+ i, 63 &- i, 63 &- 4 &* Self.turned(4, i)) } }
        if n >= 5 { for i in 0..<8 { b(&t, 16 &+ i, 31 &- i, 6 &+ Self.turned(3, 7 &- i) &<< 3) } }
        if n == 6 { for i in 0..<16 { h(&t, 32 &+ i &* 2, 33 &+ i &* 2, turned: i & 1, most) } }
        if n >= 4 { for i in 0..<4 { b(&t, 8 &+ i, 15 &- i, 12 &+ Self.turned(2, 3 &- i) &<< 4) } }
        if n >= 5 { for i in 0..<8 { h(&t, 16 &+ 2 &* i, 17 &+ 2 &* i, turned: i & 1, most) } }
        if n == 6 { for i in 0..<4 { for j in 0..<2 { f(&t, 62 &- i &* 4 &- j, 33 &+ i &* 4 &+ j, 60 &- 16 &* Self.turned(2, i) &+ 64 &* j) } } }
        if n >= 3 { for i in 0..<2 { b(&t, 4 &+ i, 7 &- i, 56 &- 32 &* i) } }
        if n >= 4 { for i in 0..<4 { h(&t, 8 &+ 2 &* i, 9 &+ 2 &* i, turned: i & 1, most) } }
        if n >= 5 { for i in 0..<2 { for j in 0..<2 { f(&t, 30 &- 4 &* i &- j, 17 &+ 4 &* i &+ j, 24 &+ j &<< 6 &+ (1 &- i) &<< 5) } } }
        if n == 6 { for i in 0..<8 { for j in 0..<2 { h(&t, 32 &+ i &* 4 &+ j, 35 &+ i &* 4 &- j, turned: i & 1, most) } } }
        f(&t, 0, 1, 32); b(&t, 2, 3, 48)
        if n >= 3 { for i in 0..<2 { h(&t, 4 &+ 2 &* i, 5 &+ 2 &* i, turned: i, most) } }
        if n >= 4 { for i in 0..<2 { f(&t, 14 &- i, 9 &+ i, 48 &+ 64 &* i) } }
        if n >= 5 { for i in 0..<4 { for j in 0..<2 { h(&t, 16 &+ 4 &* i &+ j, 19 &+ 4 &* i &- j, turned: i & 1, most) } } }
        if n == 6 { for i in 0..<2 { for j in 0..<4 { f(&t, 61 &- i &* 8 &- j, 34 &+ i &* 8 &+ j, 56 &- i &* 32 &+ (j &>> 1) &* 64) } } }
        for i in 0..<2 { h(&t, i, 3 &- i, most) }
        if n >= 3 { f(&t, 6, 5, 32) }
        if n >= 4 { for i in 0..<2 { for j in 0..<2 { h(&t, 8 &+ 4 &* i &+ j, 11 &+ 4 &* i &- j, turned: i, most) } } }
        if n >= 5 { for i in 0..<4 { f(&t, 29 &- i, 18 &+ i, 48 &+ (i &>> 1) &* 64) } }
        if n == 6 { for i in 0..<4 { for j in 0..<4 { h(&t, 32 &+ 8 &* i &+ j, 39 &+ 8 &* i &- j, turned: i & 1, most) } } }
        if n >= 3 { for i in 0..<4 { h(&t, i, 7 &- i, most) } }
        if n >= 4 { for i in 0..<2 { f(&t, 13 &- i, 10 &+ i, 32) } }
        if n >= 5 { for i in 0..<2 { for j in 0..<4 { h(&t, 16 &+ i &* 8 &+ j, 23 &+ i &* 8 &- j, turned: i, most) } } }
        if n == 6 { for i in 0..<8 { f(&t, 59 &- i, 36 &+ i, i < 4 ? 48 : 112) } }
        if n >= 4 { for i in 0..<8 { h(&t, i, 15 &- i, most) } }
        if n >= 5 { for i in 0..<4 { f(&t, 27 &- i, 20 &+ i, 32) } }
        if n == 6 { for i in 0..<8 { h(&t, 32 &+ i, 47 &- i, most); h(&t, 63 &- i, 48 &+ i, most) } }
        if n >= 5 { for i in 0..<16 { h(&t, i, 31 &- i, most) } }
        if n == 6 { for i in 0..<8 { f(&t, 55 &- i, 40 &+ i, 32) } }
        if n == 6 { for i in 0..<32 { h(&t, i, 63 &- i, most) } }
    }
    private static func sine4(_ t: inout Row) {
        let a = t[0], b = t[1], c = t[2], d = t[3]
        let s = 1321 &* a &+ 3803 &* c &+ 2482 &* d, u = 2482 &* a &- 1321 &* c &- 3803 &* d, v = 3344 &* b
        t[0] = (s &+ v &+ 2048) &>> 12; t[1] = (u &+ v &+ 2048) &>> 12
        t[2] = (3344 &* (a &- c &+ d) &+ 2048) &>> 12; t[3] = (s &+ u &- v &+ 2048) &>> 12
    }
    @inline(__always) private mutating func sine(_ n: Int, _ t: inout Row, _ most: Int32) {
        let count = 1 &<< n, old = t
        for i in 0..<count { t[i] = old[i & 1 == 1 ? i &- 1 : count &- i &- 1] }
        if n == 3 {
            for i in 0..<4 { f(&t, 2 &* i, 2 &* i &+ 1, 60 &- 16 &* i) }
            for i in 0..<4 { h(&t, i, 4 &+ i, most) }
        } else {
            for i in 0..<8 { f(&t, 2 &* i, 2 &* i &+ 1, 62 &- 8 &* i) }
            for i in 0..<8 { h(&t, i, 8 &+ i, most) }
            for i in 0..<2 { f(&t, 8 &+ 2 &* i, 9 &+ 2 &* i, 56 &- 32 &* i); f(&t, 13 &+ 2 &* i, 12 &+ 2 &* i, 8 &+ 32 &* i) }
            for i in 0..<4 { for j in 0..<2 { h(&t, 8 &* j &+ i, 4 &+ 8 &* j &+ i, most) } }
        }
        for j in 0..<count &>> 3 { for i in 0..<2 { f(&t, 4 &+ 8 &* j &+ 3 &* i, 5 &+ 8 &* j &+ i, 48 &- 32 &* i) } }
        for j in 0..<count &>> 2 { for i in 0..<2 { h(&t, 4 &* j &+ i, 2 &+ 4 &* j &+ i, most) } }
        for i in 0..<count &>> 2 { f(&t, 2 &+ 4 &* i, 3 &+ 4 &* i, 32) }
        let new = t
        for i in 0..<count {
            // Each bit is whether it changes to the next one, from the other end.
            let k = Self.turned(4, i ^ i &>> 1) &>> (4 &- n)
            t[i] = i & 1 == 1 ? 0 &- new[k] : new[k]
        }
    }
    /// Whole numbers that can be turned back without any loss.
    private static func lossless(_ t: inout Row, _ shift: Int32) {
        var a = t[0] &>> shift, c = t[1] &>> shift, d = t[2] &>> shift, b = t[3] &>> shift
        a = a &+ c; d = d &- b
        let e = (a &- d) &>> 1
        b = e &- b; c = e &- c
        t[0] = a &- b; t[1] = b; t[2] = c; t[3] = d &+ c
    }
}
