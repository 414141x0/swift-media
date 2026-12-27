// Film/AV1Grain.swift
// Adds noise to pictures, as film has it. What other pictures are made from stays without it.

/// Adds noise to one picture after the other, a band at a time.
struct GrainMaker: ~Copyable {
    typealias S = SIMD8<Int16>
    typealias I = SIMD8<Int32>
    private var job: GrainJob?, band = 0, pixels: [UInt16] = []
    /// A piece of noise for each plane, 82 numbers wide, from which all is cut, and how strong it is for each value of a pixel.
    private var pieces: InlineArray<3, [Int16]> = [[], [], []], strengths: InlineArray<3, [Int16]> = [[], [], []]
    /// The noise of 32 rows and two more, and the last two of those before, for each plane.
    private var noise = InlineArray<3, [Int16]>(repeating: []), before = InlineArray<3, [Int16]>(repeating: [])

    mutating func begin(_ j: GrainJob) {
        job = j; band = 0
        let g = j.grain, most = (1 << j.bits) - 1, middle = 128 << (j.bits - 8), shift = 12 - j.bits + g.shift
        for p in 0..<3 {
            let line = g.followsBrightness ? g.points[0] : g.points[p], w = p > 0 ? 44 : 82, h = p > 0 ? 38 : 73
            strengths[p] = Self.strengths(line, j.bits); pieces[p] = []
            noise[p] = []; before[p] = []
            if line.isEmpty || p > 0 && j.isGray { continue }
            // Noise without any structure, and then each number also depends on those before it.
            var random = Random(g.seed ^ ([0, 0xB524, 0x49D8] as InlineArray<3, Int>)[p]), all = [Int16](repeating: 0, count: 82 * h)
            for y in 0..<h { for x in 0..<w { all[y * 82 + x] = Int16(truncatingIfNeeded: (Int(AV1Tables.noise[random.next(11)]) + (1 << shift) >> 1) >> shift) } }
            let f = g.factors[p], n = 2 * g.reach * (g.reach + 1), half = 1 << (g.factorShift - 1)
            for y in 3..<h { for x in 3..<w - 3 {
                var sum = 0, i = 0
                for r in 0 - g.reach..<1 { for c in 0 - g.reach..<(r == 0 ? 0 : g.reach + 1) { sum += Int(all[(y + r) * 82 + x + c]) * Int(f[i]); i += 1 } }
                if p > 0, f.count > n {
                    let k = ((y - 3) * 2 + 3) * 82 + (x - 3) * 2 + 3, light = Int(pieces[0][k]) + Int(pieces[0][k + 1]) + Int(pieces[0][k + 82]) + Int(pieces[0][k + 83])
                    sum += (light + 2) >> 2 * Int(f[n])
                }
                all[y * 82 + x] = Int16(min(max(Int(all[y * 82 + x]) + (sum + half) >> g.factorShift, 0 - middle), most - middle))
            } }
            pieces[p] = all
        }
    }
    /// How strong noise is for each value, from some points.
    private static func strengths(_ points: [SIMD2<UInt8>], _ bits: Int) -> [Int16] {
        guard let first = points.first, let last = points.last else { return [] }
        var all = [Int](repeating: Int(first.y), count: 257)
        for (a, b) in zip(points, points.dropFirst()) where b.x > a.x {
            let wide = Int(b.x) - Int(a.x), step = (Int(b.y) - Int(a.y)) * ((65536 + wide >> 1) / wide)
            for x in 0..<wide { all[Int(a.x) + x] = Int(a.y) + (x * step + 32768) >> 16 }
        }
        for x in Int(last.x)...256 { all[x] = Int(last.y) }
        // With more bits, those between are on a line.
        let shift = bits - 8
        return (0..<1 << bits).map { let x = $0 >> shift, rest = $0 - x << shift; return Int16(truncatingIfNeeded: x == 255 || shift == 0 ? all[x] : all[x] + ((all[x + 1] - all[x]) * rest + (1 << shift) >> 1) >> shift) }
    }

    mutating func goOn() -> Progress {
        guard let j = job else { return .done }
        let l = j.frame.layout
        if j.from.count <= band { return .waits(j.from, band) }
        let source = j.from.band(band), first = band * l.high, end = min(first + l.high, l.height), g = j.grain
        // Around the picture nothing is needed, since no other is made from this one.
        pixels = source.wide
        let light = source.wide
        for y in stride(from: first, to: end, by: 32) {
            make(j, y / 32)
            let least = g.isNarrow ? 16 << (j.bits - 8) : 0, most = (1 << j.bits) - 1
            for p in 0..<3 where !pieces[p].isEmpty {
                let half = p > 0 ? 1 : 0, w = (l.width + half) >> half, from = y >> half, to = (min(y + 32, end) + half) >> half, line = Self.line(l.width)
                let high = !g.isNarrow ? most : p == 0 || j.colors.matrix == 0 ? 235 << (j.bits - 8) : 240 << (j.bits - 8), start = l.start(p, band), stride = p > 0 ? l.colorStride : l.stride
                let mix = p == 0 || g.followsBrightness ? SIMD3<Int32>(0, 64, 0) : g.mix[p - 1], add = mix.z << Int32(j.bits - 8), strength = strengths[p].span, bright = light.span.bytes, noise = noise[p].span.bytes
                var m = pixels.mutableSpan, d = m.mutableBytes
                for r in from..<to {
                    let at = start &+ r &* stride, n = (r &- from) &* line, above = l.start(0, band) &+ 2 &* r &* l.stride
                    var x = 0
                    while x < w {
                        let own = I(AV1Pixels.load(d.bytes, at &+ x))
                        var which = own
                        if p > 0 {
                            // Two pixels beside each other decide about a colour. The last one has only itself.
                            let i = above &+ 2 &* x, a = AV1Pixels.load(bright, i), b = AV1Pixels.load(bright, i &+ 8)
                            let mean = I(S(lowHalf: (a.evenHalf &+ a.oddHalf &+ 1) &>> 1, highHalf: (b.evenHalf &+ b.oddHalf &+ 1) &>> 1))
                            which = ((mean &* mix.y &+ own &* mix.x) &>> 6 &+ add).limited(Int32(most))
                        }
                        var s = I.zero
                        for k in 0..<8 { s[k] = Int32(strength[Int(which[k])]) }
                        let v = own &+ (s &* I(AV1Pixels.load(noise, n &+ x)) &+ 1 &<< Int32(g.scale &- 1)) &>> Int32(g.scale)
                        AV1Pixels.store(AV1Pixels.within(v &- Int32(least), Int32(high &- least)) &+ Int16(least), &d, at &+ x)
                        x &+= 8
                    }
                }
            }
        }
        j.frame.add(Band(wide: pixels))
        band += 1
        if band == l.count { job = nil; pixels = [] }
        return .more
    }
    private static func line(_ w: Int) -> Int { (w + 64 + 7) & ~7 }

    /// Cuts the noise of 32 rows out of the pieces.
    private mutating func make(_ j: GrainJob, _ stripe: Int) {
        let g = j.grain, l = j.frame.layout, line = Self.line(l.width), middle = 128 << (j.bits - 8), least = 0 - middle, most = (1 << j.bits) - 1 - middle
        @inline(__always) func mixed(_ old: Int16, _ new: Int16, _ a: Int, _ b: Int) -> Int16 { Int16(truncatingIfNeeded: min(max((Int(old) &* a &+ Int(new) &* b &+ 16) &>> 5, least), most)) }
        for p in 0..<3 where !pieces[p].isEmpty {
            let half = p > 0 ? 1 : 0, size = 34 >> half, step = 32 >> half, extra = size - step, piece = pieces[p]
            if noise[p].count != size * line { noise[p] = [Int16](repeating: 0, count: size * line); before[p] = [Int16](repeating: 0, count: extra * line) }
            for i in 0..<extra * line { before[p][i] = noise[p][step * line + i] }
            var random = Random(g.seed ^ ((stripe * 37 + 178) & 255) << 8 ^ (stripe * 173 + 105) & 255), all = noise[p]
            noise[p] = []
            for x in stride(from: 0, to: (l.width + half) >> half, by: step) {
                let v = random.next(8), at = p > 0 ? (6 + v & 15) * 82 + 6 + v >> 4 : (9 + (v & 15) * 2) * 82 + 9 + (v >> 4) * 2, laps = g.overlaps && x > 0 ? extra : 0
                for r in 0..<size {
                    let from = at &+ r &* 82, to = r &* line &+ x
                    for c in 0..<laps { let old = all[to &+ c], new = piece[from &+ c]; all[to &+ c] = p > 0 ? mixed(old, new, 23, 22) : c == 0 ? mixed(old, new, 27, 17) : mixed(old, new, 17, 27) }
                    for c in laps..<size { all[to &+ c] = piece[from &+ c] }
                }
            }
            if g.overlaps, stripe > 0 {
                for r in 0..<extra { for x in 0..<(l.width + half) >> half {
                    let old = before[p][r &* line &+ x], i = r &* line &+ x
                    all[i] = p > 0 ? mixed(old, all[i], 23, 22) : r == 0 ? mixed(old, all[i], 27, 17) : mixed(old, all[i], 17, 27)
                } }
            }
            noise[p] = all
        }
    }

    /// Numbers that look random, and are the same everywhere.
    private struct Random {
        private var state: Int
        init(_ seed: Int) { state = seed & 0xFFFF }
        mutating func next(_ bits: Int) -> Int {
            let bit = (state ^ state >> 1 ^ state >> 3 ^ state >> 12) & 1
            state = state >> 1 | bit << 15
            return state >> (16 - bits) & (1 << bits - 1)
        }
    }
}
