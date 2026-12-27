// Sound/Transform.swift
// From frequencies to moments.

import MediaBits

/// The transform that AAC and Vorbis are made of: from `size` numbers for frequencies, 8 for each of the places at the most, to twice as many
/// moments, of which half are the others in reverse. There have to be a power of 2 of both.
struct CosineTransform<let places: Int>: ~Copyable, Sendable {
    typealias F = SIMD4<Float>
    /// Numbers for a transform of complex ones. Places in it are always masked, so that none has to be checked.
    private typealias Numbers = InlineArray<places, F>
    private struct Turn { var c = F.zero, s = F.zero }
    private struct Turns { var r1 = F.zero, i1 = F.zero, r2 = F.zero, i2 = F.zero, r3 = F.zero, i3 = F.zero }

    let size: Int
    /// What is multiplied before and after the transform within.
    private let turns: [Turn]
    /// The same for each of its steps, for four numbers at a time in the first.
    private let steps: [Turns]
    private var re = Numbers(repeating: .zero), im = Numbers(repeating: .zero), re2 = Numbers(repeating: .zero), im2 = Numbers(repeating: .zero)

    init(size: Int) {
        self.size = size
        let h = size / 2
        turns = (0..<h / 4).map { g in
            var t = Turn()
            for l in 0..<4 { let w = sineAndCosine(.pi * Double(8 * (4 * g + l) + 1) / Double(8 * size)); t.c[l] = Float(w.cosine); t.s[l] = Float(-w.sine) }
            return t
        }
        var all: [Turns] = [], n = h
        while n >= 4 {
            func turn(_ k: Int, _ p: Int) -> (Float, Float) { let w = sineAndCosine(2 * .pi * Double(p * k) / Double(n)); return (Float(w.cosine), Float(-w.sine)) }
            let lanes = n == h ? 4 : 1
            for p in 0..<n / 4 / lanes {
                var t = Turns()
                for l in 0..<4 {
                    let q = lanes == 4 ? p * 4 + l : p
                    (t.r1[l], t.i1[l]) = turn(1, q); (t.r2[l], t.i2[l]) = turn(2, q); (t.r3[l], t.i3[l]) = turn(3, q)
                }
                all.append(t)
            }
            n /= 4
        }
        steps = all
    }

    /// The sum over all numbers from `at` on, each multiplied with the cosine for its frequency. The other half of the moments follows from these.
    mutating func run(_ x: inout MutableSpan<Float>, at: Int) {
        let g = size / 8, turns = turns.span
        var x = x.mutableBytes
        for i in 0..<g {
            let a = x.bytes.load(fromByteOffset: (at &+ 8 &* i) &* 4, as: SIMD8<Float>.self), b = x.bytes.load(fromByteOffset: (at &+ size &- 8 &- 8 &* i) &* 4, as: SIMD8<Float>.self)
            let p = a.evenHalf, q = b.oddHalf.reversed, t = turns[i]
            re[i & (places &- 1)] = p * t.c - q * t.s; im[i & (places &- 1)] = p * t.s + q * t.c
        }
        if Self.fourier(&re, &im, &re2, &im2, steps.span, g) { Self.after(&re2, &im2, turns, &x, at, g) } else { Self.after(&re, &im, turns, &x, at, g) }
    }
    @inline(__always)
    private static func after(_ u: inout Numbers, _ v: inout Numbers, _ turns: borrowing Span<Turn>, _ x: inout MutableRawSpan, _ at: Int, _ g: Int) {
        for i in 0..<g / 2 {
            // Every other number comes from the other end.
            let k = g &- 1 &- i, t = turns[i], w = turns[k]
            let a = u[i & (places &- 1)], b = v[i & (places &- 1)], c = u[k & (places &- 1)], d = v[k & (places &- 1)]
            let r = a * t.c - b * t.s, m = (F.zero - a * t.s - b * t.c).reversed, r2 = c * w.c - d * w.s, m2 = (F.zero - c * w.s - d * w.c).reversed
            x.storeBytes(of: SIMD8(r[0], m2[0], r[1], m2[1], r[2], m2[2], r[3], m2[3]), toByteOffset: (at &+ 8 &* i) &* 4, as: SIMD8<Float>.self)
            x.storeBytes(of: SIMD8(r2[0], m[0], r2[1], m[1], r2[2], m[2], r2[3], m[3]), toByteOffset: (at &+ 8 &* k) &* 4, as: SIMD8<Float>.self)
        }
    }

    /// The transform of `4 * g` complex numbers. Returns whether the result is in the second pair.
    private static func fourier(_ a: inout Numbers, _ b: inout Numbers, _ c: inout Numbers, _ d: inout Numbers, _ steps: borrowing Span<Turns>, _ g: Int) -> Bool {
        first(&a, &b, &c, &d, steps, g / 4)
        var n = g, s = 1, at = g / 4, isSecond = true
        while n >= 4 {
            let m = n / 4
            if isSecond { step(&c, &d, &a, &b, steps, at, m, s) } else { step(&a, &b, &c, &d, steps, at, m, s) }
            at += m; s *= 4; n = m
            isSecond.toggle()
        }
        if n == 2 {
            if isSecond { last(&c, &d, &a, &b, s) } else { last(&a, &b, &c, &d, s) }
            isSecond.toggle()
        }
        return isSecond
    }
    private static func last(_ a: inout Numbers, _ b: inout Numbers, _ c: inout Numbers, _ d: inout Numbers, _ s: Int) {
        for q in 0..<s {
            let a0 = a[q & (places &- 1)], a1 = a[(q &+ s) & (places &- 1)], b0 = b[q & (places &- 1)], b1 = b[(q &+ s) & (places &- 1)]
            c[q & (places &- 1)] = a0 + a1; c[(q &+ s) & (places &- 1)] = a0 - a1
            d[q & (places &- 1)] = b0 + b1; d[(q &+ s) & (places &- 1)] = b0 - b1
        }
    }
    /// Four parts become one: reads four numbers that are `far` from each other, and gives the four that they become.
    @inline(__always) private static func butterfly(_ a: inout Numbers, _ b: inout Numbers, _ i: Int, _ far: Int, _ w: Turns) -> (F, F, F, F, F, F, F, F) {
        let a0 = a[i & (places &- 1)], a1 = a[(i &+ far) & (places &- 1)], a2 = a[(i &+ 2 &* far) & (places &- 1)], a3 = a[(i &+ 3 &* far) & (places &- 1)]
        let b0 = b[i & (places &- 1)], b1 = b[(i &+ far) & (places &- 1)], b2 = b[(i &+ 2 &* far) & (places &- 1)], b3 = b[(i &+ 3 &* far) & (places &- 1)]
        let p = a0 + a2, q = a0 - a2, r = a1 + a3, s = a1 - a3, p2 = b0 + b2, q2 = b0 - b2, r2 = b1 + b3, s2 = b1 - b3
        let u1 = q + s2, v1 = q2 - s, u2 = p - r, v2 = p2 - r2, u3 = q - s2, v3 = q2 + s
        return (p + r, u1 * w.r1 - v1 * w.i1, u2 * w.r2 - v2 * w.i2, u3 * w.r3 - v3 * w.i3, p2 + r2, u1 * w.i1 + v1 * w.r1, u2 * w.i2 + v2 * w.r2, u3 * w.i3 + v3 * w.r3)
    }
    /// `s` is how many groups of four lie next to each other already.
    private static func step(
        _ a: inout Numbers, _ b: inout Numbers, _ c: inout Numbers, _ d: inout Numbers, _ steps: borrowing Span<Turns>, _ at: Int, _ m: Int, _ s: Int
    ) {
        for p in 0..<m {
            let w = steps[at &+ p]
            for q in 0..<s {
                let v = butterfly(&a, &b, p &* s &+ q, m &* s, w), o = 4 &* p &* s &+ q
                c[o & (places &- 1)] = v.0; c[(o &+ s) & (places &- 1)] = v.1; c[(o &+ 2 &* s) & (places &- 1)] = v.2; c[(o &+ 3 &* s) & (places &- 1)] = v.3
                d[o & (places &- 1)] = v.4; d[(o &+ s) & (places &- 1)] = v.5; d[(o &+ 2 &* s) & (places &- 1)] = v.6; d[(o &+ 3 &* s) & (places &- 1)] = v.7
            }
        }
    }
    /// The first step, where the four numbers that belong together have to come next to each other.
    private static func first(_ a: inout Numbers, _ b: inout Numbers, _ c: inout Numbers, _ d: inout Numbers, _ steps: borrowing Span<Turns>, _ m: Int) {
        @inline(__always) func put(_ a: F, _ b: F, _ c: F, _ d: F, _ to: inout Numbers, _ i: Int) {
            let p = SIMD8(lowHalf: a, highHalf: b), q = SIMD8(lowHalf: c, highHalf: d)
            let even = SIMD8(lowHalf: p.evenHalf, highHalf: q.evenHalf), odd = SIMD8(lowHalf: p.oddHalf, highHalf: q.oddHalf)
            to[i & (places &- 1)] = even.evenHalf; to[(i &+ 1) & (places &- 1)] = odd.evenHalf; to[(i &+ 2) & (places &- 1)] = even.oddHalf; to[(i &+ 3) & (places &- 1)] = odd.oddHalf
        }
        for p in 0..<m {
            let v = butterfly(&a, &b, p, m, steps[p])
            put(v.0, v.1, v.2, v.3, &c, 4 &* p); put(v.4, v.5, v.6, v.7, &d, 4 &* p)
        }
    }
}
