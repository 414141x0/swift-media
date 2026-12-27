// Sound/MixedTransform.swift
// From frequencies to moments, for sizes that aren't powers of 2.

import MediaBits

/// The transform that Opus is made of, for 120, 240, 480 or 960 numbers. Within it four transforms of complex numbers run next to each other,
/// one in each lane, and become one at the end.
struct MixedTransform: ~Copyable {
    typealias F = SIMD4<Float>
    private struct Turn { var c = F.zero, s = F.zero }
    /// One step of the transforms within: `radix` parts become one. Its turns are for each place, `radix - 1` of them.
    private struct Step { var radix = 0, turns: [Float] = [] }

    let size: Int
    /// What is multiplied before and after, and what makes one of the four.
    private let turns: [Turn], joins: [Turn]
    private let steps: [Step]
    private var a: [F], b: [F], flat: [Float]

    init(size: Int) {
        self.size = size
        let g = size / 8, h = 4 * g
        turns = (0..<g).map { i in
            var t = Turn()
            for l in 0..<4 { let w = sineAndCosine(.pi * Double(8 * (4 * i + l) + 1) / Double(8 * size)); t.c[l] = Float(w.cosine); t.s[l] = Float(-w.sine) }
            return t
        }
        joins = (0..<g).map { j in
            var t = Turn()
            for l in 0..<4 { let w = sineAndCosine(2 * .pi * Double(j * l) / Double(h)); t.c[l] = Float(w.cosine); t.s[l] = Float(-w.sine) }
            return t
        }
        var n = g, all: [Step] = []
        while n > 1 {
            let r = n % 5 == 0 ? 5 : n % 3 == 0 ? 3 : n % 4 == 0 ? 4 : 2
            var t: [Float] = []
            for p in 0..<n / r { for k in 1..<r { let w = sineAndCosine(2 * .pi * Double(p * k) / Double(n)); t += [Float(w.cosine), Float(-w.sine)] } }
            all.append(Step(radix: r, turns: t))
            n /= r
        }
        steps = all
        // Real parts first, then the imaginary ones.
        a = [F](repeating: .zero, count: 2 * g + 8); b = a
        flat = [Float](repeating: 0, count: 2 * h + 16)
    }

    /// The sum over all numbers of `x`, every `far`th from `from` on, each multiplied with the cosine for its frequency. It comes to `to`.
    mutating func run(_ x: borrowing Span<Float>, from: Int, far: Int, to out: inout InlineArray<960, Float>) {
        let g = size / 8, turns = turns.span
        var u = a.mutableSpan
        for i in 0..<g {
            var p = F.zero, q = F.zero
            for l in 0..<4 { p[l] = x[from &+ (8 &* i &+ 2 &* l) &* far]; q[l] = x[from &+ (size &- 1 &- 8 &* i &- 2 &* l) &* far] }
            let t = turns[i]
            u[i] = p * t.c - q * t.s; u[g &+ i] = p * t.s + q * t.c
        }
        var n = g, s = 1, isSecond = false
        for step in steps {
            if isSecond { Self.pass(b.span, &a, step, n, s, g) } else { Self.pass(a.span, &b, step, n, s, g) }
            n /= step.radix; s *= step.radix
            isSecond.toggle()
        }
        if isSecond { Self.join(b.span, joins, g, &flat) } else { Self.join(a.span, joins, g, &flat) }
        let f = flat.span.bytes, h = 4 * g + 4
        var o = out.mutableSpan
        for i in 0..<(g + 1) / 2 {
            // Every other number comes from the other end.
            let k = g &- 1 &- i, t = turns[i], w = turns[k]
            @inline(__always) func four(_ j: Int) -> F { f.load(fromByteOffset: 4 &* j, as: F.self) }
            let a = four(4 &* i), b = four(h &+ 4 &* i), c = four(4 &* k), d = four(h &+ 4 &* k)
            let r = a * t.c - b * t.s, m = (F.zero - a * t.s - b * t.c).reversed, r2 = c * w.c - d * w.s, m2 = (F.zero - c * w.s - d * w.c).reversed
            for l in 0..<4 {
                o[8 &* i &+ 2 &* l] = r[l]; o[8 &* i &+ 2 &* l &+ 1] = m2[l]
                o[8 &* k &+ 2 &* l] = r2[l]; o[8 &* k &+ 2 &* l &+ 1] = m[l]
            }
        }
    }

    /// One step for all four transforms. `s` parts lie next to each other already.
    private static func pass(_ x: borrowing Span<F>, _ y: inout [F], _ step: borrowing Step, _ n: Int, _ s: Int, _ g: Int) {
        let r = step.radix, m = n / r, far = m * s, turns = step.turns.span
        var y = y.mutableSpan
        for p in 0..<m {
            let w = p &* (r &- 1) &* 2
            @inline(__always) func put(_ re: F, _ im: F, _ k: Int, _ q: Int, _ y: inout MutableSpan<F>) {
                let o = q &+ s &* (r &* p &+ k)
                if k == 0 { y[o] = re; y[g &+ o] = im; return }
                let c = turns[w &+ 2 &* k &- 2], d = turns[w &+ 2 &* k &- 1]
                y[o] = re * c - im * d; y[g &+ o] = re * d + im * c
            }
            for q in 0..<s {
                let i = q &+ s &* p
                let a0 = x[i], b0 = x[g &+ i], a1 = x[i &+ far], b1 = x[g &+ i &+ far]
                if r == 2 { put(a0 + a1, b0 + b1, 0, q, &y); put(a0 - a1, b0 - b1, 1, q, &y); continue }
                let a2 = x[i &+ 2 &* far], b2 = x[g &+ i &+ 2 &* far]
                if r == 3 {
                    let t = a1 + a2, u = b1 + b2, v = (a1 - a2) * 0.8660254, z = (b1 - b2) * 0.8660254, c = a0 - t * 0.5, d = b0 - u * 0.5
                    put(a0 + t, b0 + u, 0, q, &y); put(c + z, d - v, 1, q, &y); put(c - z, d + v, 2, q, &y)
                    continue
                }
                let a3 = x[i &+ 3 &* far], b3 = x[g &+ i &+ 3 &* far]
                if r == 4 {
                    let t = a0 + a2, u = b0 + b2, v = a0 - a2, z = b0 - b2, t1 = a1 + a3, u1 = b1 + b3, v1 = a1 - a3, z1 = b1 - b3
                    put(t + t1, u + u1, 0, q, &y); put(v + z1, z - v1, 1, q, &y); put(t - t1, u - u1, 2, q, &y); put(v - z1, z + v1, 3, q, &y)
                    continue
                }
                let a4 = x[i &+ 4 &* far], b4 = x[g &+ i &+ 4 &* far]
                let t1 = a1 + a4, u1 = b1 + b4, v1 = a1 - a4, z1 = b1 - b4, t2 = a2 + a3, u2 = b2 + b3, v2 = a2 - a3, z2 = b2 - b3
                let c1 = a0 + t1 * 0.30901699 - t2 * 0.80901699, d1 = b0 + u1 * 0.30901699 - u2 * 0.80901699
                let c2 = a0 - t1 * 0.80901699 + t2 * 0.30901699, d2 = b0 - u1 * 0.80901699 + u2 * 0.30901699
                let e1 = v1 * 0.95105652 + v2 * 0.58778525, f1 = z1 * 0.95105652 + z2 * 0.58778525
                let e2 = v1 * 0.58778525 - v2 * 0.95105652, f2 = z1 * 0.58778525 - z2 * 0.95105652
                put(a0 + t1 + t2, b0 + u1 + u2, 0, q, &y)
                put(c1 + f1, d1 - e1, 1, q, &y); put(c2 + f2, d2 - e2, 2, q, &y); put(c2 - f2, d2 + e2, 3, q, &y); put(c1 - f1, d1 + e1, 4, q, &y)
            }
        }
    }

    /// Makes one transform of the four.
    private static func join(_ x: borrowing Span<F>, _ joins: [Turn], _ g: Int, _ flat: inout [Float]) {
        let h = 4 * g + 4, joins = joins.span
        var flat = flat.mutableSpan, o = flat.mutableBytes
        @inline(__always) func turned(_ a: F, _ b: F, _ c: F, _ d: F) -> (F, F, F, F) {
            let p = SIMD8(lowHalf: a, highHalf: b), q = SIMD8(lowHalf: c, highHalf: d)
            let even = SIMD8(lowHalf: p.evenHalf, highHalf: q.evenHalf), odd = SIMD8(lowHalf: p.oddHalf, highHalf: q.oddHalf)
            return (even.evenHalf, odd.evenHalf, even.oddHalf, odd.oddHalf)
        }
        // From the last to the first, since what is too much is written over.
        for i in stride(from: (g - 1) / 4 * 4, through: 0, by: -4) {
            @inline(__always) func value(_ j: Int) -> (F, F) {
                guard j < g else { return (.zero, .zero) }
                let a = x[j], b = x[g &+ j], t = joins[j]
                return (a * t.c - b * t.s, a * t.s + b * t.c)
            }
            let v0 = value(i), v1 = value(i &+ 1), v2 = value(i &+ 2), v3 = value(i &+ 3)
            let a = turned(v0.0, v1.0, v2.0, v3.0), b = turned(v0.1, v1.1, v2.1, v3.1)
            let t = a.0 + a.2, u = b.0 + b.2, v = a.0 - a.2, z = b.0 - b.2, t1 = a.1 + a.3, u1 = b.1 + b.3, v1_ = a.1 - a.3, z1 = b.1 - b.3
            @inline(__always) func put(_ re: F, _ im: F, _ k: Int, _ o: inout MutableRawSpan) {
                o.storeBytes(of: re, toByteOffset: 4 &* (i &+ k &* g), as: F.self); o.storeBytes(of: im, toByteOffset: 4 &* (h &+ i &+ k &* g), as: F.self)
            }
            put(t + t1, u + u1, 0, &o); put(v + z1, z - v1_, 1, &o); put(t - t1, u - u1, 2, &o); put(v - z1, z + v1_, 3, &o)
        }
    }
}
