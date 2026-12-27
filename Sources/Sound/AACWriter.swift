// Sound/AACWriter.swift
// Leaves out of sound what the ear doesn't hear, and writes the rest as Advanced Audio Coding.

import MediaBits
import Movies
import Parallel
import SIMDKit
internal import _Concurrency

/// Writes frames of 1024 samples, each on its own, so that many can be made at the same time.
struct AACWriter: ~Copyable {
    let settings: AACSettings
    /// Which channels are written together: one alone, two that are alike, or the one for the lowest sounds.
    private enum Element { case one(Int), two(Int, Int), low(Int) }
    private let elements: [Element]
    private let long: Bands, short: Bands
    private var slow = CosineTransform<128>(size: 1024), fast = CosineTransform<128>(size: 128)
    private var parts: [Part]

    /// The bands of one size of block, and what is known of the ear for each.
    private struct Bands {
        /// Where each begins, and the end of the last.
        var edges: [Int]
        /// How much less of a sound is left in the band above and in the one below, and the least that is heard at all.
        var up: [Float], down: [Float], quiet: [Float]
        var count: Int { edges.count - 1 }

        init(_ widths: [UInt8], _ rate: Int, size: Int, limit: Double) {
            var edges = [0]
            let step = Double(rate) / 2 / Double(size)
            for w in widths where Double(edges[edges.count - 1]) * step < limit { edges.append(edges[edges.count - 1] + Int(w)) }
            self.edges = edges
            func bark(_ f: Double) -> Double { 13 * arcTangent(0.00076 * f) + 3.5 * arcTangent(f * f / 56_250_000) }
            let places = (0..<edges.count - 1).map { bark(Double(edges[$0] + edges[$0 + 1]) / 2 * step) }
            func power(_ decibels: Double) -> Float { Float(exponential(decibels / 10 * 2.302585092994046)) }
            up = places.indices.map { $0 == 0 ? 0 : power(-15 * (places[$0] - places[$0 - 1])) }
            down = places.indices.map { $0 + 1 == places.count ? 0 : power(-30 * (places[$0 + 1] - places[$0])) }
            quiet = places.indices.map { k in
                let f = max(Double(edges[k] + edges[k + 1]) / 2 * step / 1000, 0.02), root = exponential(-0.8 * Maths.log2(f) * 0.6931471805599453)
                let level = 3.64 * root - 6.5 * exponential(-0.6 * (f - 3.3) * (f - 3.3)) + 0.001 * f * f * f * f
                // The loudest sound has about 62 decibels in these numbers, and is taken to have 100 where it is heard.
                return power(min(level, 60) - 38) * Float(size) / 1024
            }
        }
    }
    /// One channel of a frame. Bands of short blocks that are written together follow each other.
    private struct Part {
        var kind = 0, groups = InlineArray<8, Int>(repeating: 0), groupCount = 1
        var x = [Float](repeating: 0, count: 1024 + 8), q = [Int32](repeating: 0, count: 1024 + 8)
        /// For each band where it begins, how loud it is, how much noise it may have, and how it is written.
        var edges: [Int] = [], energy: [Float] = [], noise: [Float] = [], levels: [Int] = [], books: [Int] = []
        /// How many bands of each group there are, and are written.
        var bands = 0, used = 0
    }

    init(rate: Int, channels: Int, bitsPerSecond: Int) {
        precondition(1...8 ~= channels && channels != 7, "AAC has one to six channels, or eight")
        settings = AACSettings(rate: rate, channels: channels)
        elements = switch channels {
        case 1: [.one(0)]
        case 2: [.two(0, 1)]
        case 3: [.one(2), .two(0, 1)]
        case 4: [.one(2), .two(0, 1), .one(3)]
        case 5: [.one(2), .two(0, 1), .two(3, 4)]
        case 6: [.one(2), .two(0, 1), .two(4, 5), .low(3)]
        default: [.one(2), .two(6, 7), .two(0, 1), .two(4, 5), .low(3)]
        }
        // Fewer bits are better spent on fewer frequencies.
        let each = Double(bitsPerSecond) / Double(channels), limits = [(16_000.0, 7_000.0), (32_000, 13_000), (48_000, 15_500), (64_000, 17_500), (96_000, 20_000)]
        var limit = limits[0].1
        for (a, b) in zip(limits, limits.dropFirst()) where each > a.0 { limit = a.1 + (b.1 - a.1) * min((each - a.0) / (b.0 - a.0), 1) }
        let table = AACTables.rates[settings.rateIndex]
        long = Bands(AACTables.long[table], rate, size: 1024, limit: limit); short = Bands(AACTables.short[table], rate, size: 128, limit: limit)
        parts = [Part](repeating: Part(), count: 2)
    }

    // MARK: - Which blocks are short

    /// For each frame how its blocks are cut: 0 for a long one, 1 before short ones, 2 for eight short ones, 3 after them.
    ///
    /// Noise is spread over a whole block. Before a sudden sound it would be heard, so blocks have to be short there.
    static func kinds(_ s: Samples, frames: Int) async -> [UInt8] {
        let n = s.channels, blocks = s.count / 128
        // How much there is in 128 samples of what changes quickly from one to the next.
        let energies = await (0..<(blocks + 511) / 512).concurrentMap { p in
            [Float](capacity: 512 * n) { out in
                let values = s.values.span
                for k in p * 512..<min(p * 512 + 512, blocks) {
                    for c in 0..<n {
                        var e: Float = 0, i = max(k * 128, 2) * n + c
                        for _ in 0..<(k == 0 ? 126 : 128) { let d = values[i] - 1.5 * values[i &- n] + 0.5 * values[i &- 2 &* n]; e += d * d; i &+= n }
                        out.append(e)
                    }
                }
            }
        }.flatMap { $0 }
        var isShort = [Bool](repeating: false, count: frames + 2)
        for c in 0..<n {
            var mean: Float = 0
            for k in 0..<blocks {
                let e = energies[k * n + c]
                // Sample 0 is where the second frame begins. A frame has its short blocks around its middle.
                if e > 10 * mean, e > 1e-4 { isShort[(k * 128 + 512) / 1024] = true }
                mean = 0.7 * mean + 0.3 * e
            }
        }
        return (0..<frames).map { i in
            let after = isShort[i + 1], before = i > 0 && isShort[i - 1]
            return isShort[i] || before && after ? 2 : after ? 1 : before ? 3 : 0
        }
    }

    // MARK: - A frame

    /// Writes one frame. The more `less` is, the more noise it has.
    mutating func write(_ s: Samples, _ number: Int, kinds: [UInt8], less: Float) -> [UInt8] {
        var b = BitWriter(capacity: 1024), tags = SIMD4<Int>.zero
        for e in elements {
            switch e {
            case .one(let c), .low(let c):
                var id = 0, kind = Int(kinds[number])
                if case .low = e { id = 3; kind = 0 }
                prepare(s, number, c, 0, kind)
                Self.group(&parts, 1); Self.measure(&parts[0], kind == 2 ? short : long)
                Self.quantize(&parts[0], less)
                b.put(id, 3); b.put(tags[id], 4); tags[id] += 1
                parts[0].used = Self.last(parts[0])
                Self.channel(&b, parts[0], hasShape: true)
            case .two(let l, let r):
                let kind = Int(kinds[number]), bands = kind == 2 ? short : long
                prepare(s, number, l, 0, kind); prepare(s, number, r, 1, kind)
                Self.group(&parts, 2)
                for k in 0..<2 { Self.measure(&parts[k], bands) }
                let pairs = Self.pair(&parts)
                for k in 0..<2 { Self.quantize(&parts[k], less) }
                let used = max(Self.last(parts[0]), Self.last(parts[1]))
                parts[0].used = used; parts[1].used = used
                b.put(1, 3); b.put(tags[1], 4); tags[1] += 1
                b.put(true)
                Self.shape(&b, parts[0])
                let count = pairs.reduce(0) { $0 + ($1 ? 1 : 0) }
                b.put(count == 0 ? 0 : count == pairs.count ? 2 : 1, 2)
                if count > 0, count < pairs.count { for g in 0..<parts[0].groupCount { for k in 0..<used { b.put(pairs[g * parts[0].bands + k]) } } }
                for k in 0..<2 { Self.channel(&b, parts[k], hasShape: false) }
            }
        }
        b.put(7, 3); b.align()
        return b.bytes
    }

    /// Gets the frequencies of a channel.
    private mutating func prepare(_ s: Samples, _ number: Int, _ c: Int, _ index: Int, _ kind: Int) {
        // Half of a frame is that of the last one.
        let first = (number - 1) * 1024, n = s.channels, count = s.count
        var time = InlineArray<2048, Float>(repeating: 0)
        do {
            let v = s.values.span
            for i in max(0, -first)..<max(min(2048, count - first), max(0, -first)) { time[i] = v[(first &+ i) &* n &+ c] }
        }
        parts[index].kind = kind
        let soft = AACDecoder.windows[0], steep = AACDecoder.windows[2]
        if kind == 2 {
            for w in 0..<8 { Self.fold(time.span, 448 + 128 * w, &parts[index].x, 128 * w, 128, steep.span, 0, steep.span); var x = parts[index].x.mutableSpan; fast.run(&x, at: 128 * w) }
        } else {
            Self.fold(time.span, 0, &parts[index].x, 0, 1024, soft.span, kind, steep.span)
            var x = parts[index].x.mutableSpan
            slow.run(&x, at: 0)
        }
    }
    /// Makes `n` numbers of twice as many moments, so that the halves of two blocks give the moments back.
    private static func fold(_ s: borrowing Span<Float>, _ from: Int, _ out: inout [Float], _ at: Int, _ n: Int, _ window: borrowing Span<Float>, _ kind: Int, _ steep: borrowing Span<Float>) {
        var o = out.mutableSpan
        let h = n / 2
        // How loud a moment is from the start of a rising half. That of a short block has only 128 in the middle.
        for i in 0..<h {
            var a = window[i], b = window[n &- 1 &- i], c = b, d = a
            if kind != 0 {
                let (l, r) = i < 448 ? (Float(0), Float(1)) : (steep[i &- 448], steep[575 &- i])
                if kind == 3 { a = l; b = r } else { c = r; d = l }
            }
            o[at &+ h &+ i] = 2 * (s[from &+ i] * a - s[from &+ n &- 1 &- i] * b)
            o[at &+ h &- 1 &- i] = -2 * (s[from &+ n &+ i] * c + s[from &+ 2 &* n &- 1 &- i] * d)
        }
    }

    // MARK: - What is heard

    /// Puts short blocks that are about as loud together, and orders their numbers by bands.
    private static func group(_ parts: inout [Part], _ n: Int) {
        for k in 0..<n { parts[k].groupCount = 1; parts[k].groups[0] = 1 }
        guard parts[0].kind == 2 else { return }
        var mean: Float = 0
        for w in 0..<8 {
            var e: Float = 1e-3
            for k in 0..<n { let all = parts[k].x, x = all.span; for i in w * 128 + 4..<w * 128 + 128 { e += x[i] * x[i] } }
            if w > 0 {
                let g = parts[0].groupCount - 1, isAlike = e < 4 * mean && mean < 4 * e
                for k in 0..<n { if isAlike { parts[k].groups[g] += 1 } else { parts[k].groups[g + 1] = 1; parts[k].groupCount += 1 } }
                if isAlike { mean = mean * 0.5 + e * 0.5; continue }
            }
            mean = e
        }
    }
    private static func measure(_ p: inout Part, _ b: Bands) {
        let n = b.count
        p.bands = n; p.edges = [0]
        if p.kind == 2 {
            let old = p.x
            var at = 0, window = 0
            for g in 0..<p.groupCount {
                for k in 0..<n {
                    for w in window..<window + p.groups[g] { for i in b.edges[k]..<b.edges[k + 1] { p.x[at] = old[w * 128 + i]; at += 1 } }
                    p.edges.append(at)
                }
                window += p.groups[g]
            }
        } else { p.edges = b.edges }
        let all = p.edges.count - 1, numbers = p.x, x = numbers.span, edges = p.edges
        p.energy = (0..<all).map { k in var e: Float = 0; for i in edges[k]..<edges[k + 1] { e += x[i] * x[i] }; return e }
        // Noise that is 29 decibels below a sound isn't heard next to it, nor is some in the bands around it.
        p.noise = p.energy.map { $0 * 0.00126 }
        for g in 0..<p.groupCount {
            let o = g * n
            if n > 1 {
                for k in 1..<n { p.noise[o + k] = max(p.noise[o + k], p.noise[o + k - 1] * b.up[k]) }
                for k in (0..<n - 1).reversed() { p.noise[o + k] = max(p.noise[o + k], p.noise[o + k + 1] * b.down[k]) }
            }
            for k in 0..<n { p.noise[o + k] = max(p.noise[o + k], b.quiet[k] * Float(p.groups[g])) }
        }
    }
    /// Writes the mean and the difference of two channels where that is less. Says for which bands.
    private static func pair(_ parts: inout [Part]) -> [Bool] {
        let edges = parts[0].edges, n = edges.count - 1
        var l = parts[0].x, r = parts[1].x, pairs = [Bool](repeating: false, count: n)
        for k in 0..<n {
            var m: Float = 0, s: Float = 0
            for i in edges[k]..<edges[k + 1] { let a = (l[i] + r[i]) * 0.5, b = (l[i] - r[i]) * 0.5; m += a * a; s += b * b }
            let el = parts[0].energy[k], er = parts[1].energy[k], nl = parts[0].noise[k], nr = parts[1].noise[k], both = min(nl, nr) * 0.5
            func need(_ e: Float, _ n: Float) -> Float { max(e / n, 1) }
            if need(m, both) * need(s, both) <= need(el, nl) * need(er, nr) {
                pairs[k] = true
                for i in edges[k]..<edges[k + 1] { let a = (l[i] + r[i]) * 0.5; r[i] = (l[i] - r[i]) * 0.5; l[i] = a }
                parts[0].energy[k] = m; parts[1].energy[k] = s; parts[0].noise[k] = both; parts[1].noise[k] = both
            }
        }
        parts[0].x = l; parts[1].x = r
        return pairs
    }

    // MARK: - Steps

    /// How large a step of a level is, and what the numbers are divided by before they are written.
    private static let steps: [(size: Float, inverse: Float)] = (0..<256).map { (Float(twoToThe(quarters: $0 - 160)), Float(1 / twoToThe(quarters: $0 - 160))) }
    private static let powers: [Float] = (0..<8192).map { Float(powerOf43(Double($0))) }

    /// Finds the coarsest steps for each band that make no more noise than it may have.
    private static func quantize(_ p: inout Part, _ less: Float) {
        let n = p.edges.count - 1, unit: Float = p.kind == 2 ? 8 : 1
        p.levels = [Int](repeating: 0, count: n); p.books = [Int](repeating: 0, count: n)
        let numbers = p.x, x = numbers.span
        var written: [Int32] = []
        swap(&written, &p.q)
        defer { swap(&written, &p.q) }
        var q = written.mutableSpan
        // How many numbers of a band aren't about nothing.
        var active = [Float](repeating: 0, count: n)
        for k in 0..<n {
            let from = p.edges[k], to = p.edges[k + 1], e = p.energy[k]
            var noise = p.noise[k], form: Float = 0, most: Float = 0
            let isHeard = e > noise
            if less >= 0 { let r = (noise * unit * (1 + 10 * less)).squareRoot().squareRoot() + less, rr = r * r; noise = rr * rr / unit } else { noise *= Float(exponential(Double(less))) }
            // Holes sound worse than noise. But where bits are few, it is the highest sounds that can be missed.
            let place = Float(k % p.bands) / Float(p.bands), share = 0.25 + max(less, 0) * (0.2 + 3 * place * place)
            if isHeard, share < 1 { noise = min(noise, e * min(share, 0.7)) }
            if noise >= e { for i in from..<to { q[i] = 0 }; p.levels[k] = -1; continue }
            for i in from..<to { let v = x[i].magnitude; form += v.squareRoot(); most = max(most, v) }
            // The noise of a step follows from the numbers' roots, as they are written as powers of 3/4.
            let step = noise / (0.148 * form)
            var level = Int((Float(8.0 / 3) * Self.log2(step)).rounded(.down)) + 160
            // The largest number has to fit.
            let least = Int((4 * (Self.log2(most) - 17.3)).rounded(.up)) + 160
            level = min(max(level, least, 0), 255)
            var made = Self.quantize(x, &q, from, to, level)
            var tries = 0
            while made > noise, level > max(least, 0), tries < 4 { level -= 1; tries += 1; made = Self.quantize(x, &q, from, to, level) }
            if tries == 0 {
                while level < 255, tries < 6 { let next = Self.quantize(x, &q, from, to, level + 1); tries += 1; if next > noise { break }; level += 1 }
                _ = Self.quantize(x, &q, from, to, level)
            }
            p.levels[k] = level
            active[k] = form / (e / Float(to - from)).squareRoot().squareRoot()
        }
        smooth(&p.levels, active)
        for k in 0..<n where p.levels[k] >= 0 {
            var most: Float = 0
            for i in p.edges[k]..<p.edges[k + 1] { most = max(most, x[i].magnitude) }
            p.levels[k] = min(max(p.levels[k], Int((4 * (Self.log2(most) - 17.3)).rounded(.up)) + 160, 0), 255)
            _ = Self.quantize(x, &q, p.edges[k], p.edges[k + 1], p.levels[k])
        }
        // Levels that follow each other can differ by 60 at the most.
        var last = -1
        for k in Array(0..<n) + (0..<n).reversed() where p.levels[k] >= 0 {
            if last >= 0, p.levels[k] > last + 60 { p.levels[k] = last + 60; _ = Self.quantize(x, &q, p.edges[k], p.edges[k + 1], last + 60) }
            last = p.levels[k]
        }
    }
    /// Moves levels a little where the way from one to the next is shorter then. Only the differences are written, and small ones are short.
    private static func smooth(_ levels: inout [Int], _ active: [Float]) {
        typealias Row = InlineArray<9, Float>
        var costs = Row(repeating: 0), ways: [InlineArray<9, Int8>] = [], last = -1
        let table = AACTables.scales, scales = table.span
        for k in levels.indices where levels[k] >= 0 {
            var new = Row(repeating: 0), way = InlineArray<9, Int8>(repeating: 0)
            for d in 0..<9 {
                // A step more takes 3/16 of a bit less for each number, and makes 30 % more noise.
                let own = active[k] * (0.72 * changes[d] - 0.1875 * Float(d - 4))
                var best = Float.infinity
                if last < 0 { best = 0 } else {
                    for o in 0..<9 {
                        let step = levels[k] + d - levels[last] - o
                        if abs(step) > 60 { continue }
                        let c = costs[o] + Float(scales[step + 60] >> 20)
                        if c < best { best = c; way[d] = Int8(o) }
                    }
                }
                new[d] = best + own
            }
            costs = new; ways.append(way); last = k
        }
        guard last >= 0 else { return }
        var d = 0, row = ways.count - 1
        for o in 1..<9 where costs[o] < costs[d] { d = o }
        guard costs[d] < .infinity else { return }
        for k in levels.indices.reversed() where levels[k] >= 0 { levels[k] += d - 4; d = Int(ways[row][d]); row -= 1 }
    }
    private static let changes: [Float] = (-4...4).map { Float(exponential(0.375 * 0.6931471805599453 * Double($0))) }
    /// Writes the numbers of a band in steps, and returns how much noise that makes.
    private static func quantize(_ x: borrowing Span<Float>, _ q: inout MutableSpan<Int32>, _ from: Int, _ to: Int, _ level: Int) -> Float {
        typealias F = SIMD4<Float>
        let s = steps[level], d = x.bytes
        var sum = F.zero, o = q.mutableBytes, i = from
        // All bands have a multiple of four numbers.
        while i < to {
            let v = d.load(fromByteOffset: i &* 4, as: F.self), a = v.greater(F.zero - v), r = a * s.inverse, h = r.squareRoot(), y = (h * h.squareRoot() + 0.4054).rounded(.towardZero).lesser(F(repeating: 8191))
            let n = y.nearest
            var back = F.zero
            for l in 0..<4 { back[l] = powers[Int(n[l]) & 8191] }
            let e = a - back * s.size
            sum += e * e
            o.storeBytes(of: n.replacing(with: 0 &- n, where: v .< 0), toByteOffset: i &* 4, as: SIMD4<Int32>.self)
            i &+= 4
        }
        return sum.sum()
    }
    private static func log2(_ x: Float) -> Float { Float(Maths.log2(Double(max(x, 1e-20)))) }
    /// How many bands of a group have to be written.
    private static func last(_ p: Part) -> Int {
        let q = p.q.span
        var most = 0
        for k in 0..<p.edges.count - 1 where k % p.bands >= most && p.levels[k] >= 0 { for i in p.edges[k]..<p.edges[k + 1] where q[i] != 0 { most = k % p.bands + 1; break } }
        return most
    }

    // MARK: - Bits

    /// For all books one after the other the code of each number or pair of them, and how many bits it takes with its signs.
    private static let books: (starts: [Int], codes: [UInt32], lengths: [UInt8]) = {
        var starts = [0], lengths: [UInt8] = []
        for k in 1...11 {
            let at = lengths.count, base = bases[k], n = k < 5 ? 81 : base * base
            starts.append(at)
            for v in 0..<n {
                var signs = 0, w = v
                if hasSigns(k) { for _ in 0..<(k < 5 ? 4 : 2) { if w % base != 0 { signs += 1 }; w /= base } }
                lengths.append(UInt8(Int(AACTables.numbers[at + v] >> 20) + signs))
            }
        }
        return (starts, AACTables.numbers, lengths)
    }()
    private static let bases = [0, 3, 3, 3, 3, 9, 9, 8, 8, 13, 13, 17]
    private static func hasSigns(_ book: Int) -> Bool { book == 3 || book == 4 || book > 6 }

    private static func shape(_ b: inout BitWriter, _ p: Part) {
        b.put(0, 1); b.put(p.kind, 2); b.put(0, 1)
        if p.kind != 2 { b.put(p.used, 6); b.put(0, 1); return }
        b.put(p.used, 4)
        var starts = 0, w = 0
        for g in 0..<p.groupCount { starts |= 1 << (7 - w); w += p.groups[g] }
        b.put(~starts, 7)
    }
    private static func channel(_ b: inout BitWriter, _ part: Part, hasShape: Bool) {
        var p = part
        let sections = divide(&p), isShort = p.kind == 2, width = isShort ? 3 : 5
        var first = 100
        for g in (0..<p.groupCount).reversed() { for k in (0..<p.used).reversed() where p.books[g * p.bands + k] != 0 { first = p.levels[g * p.bands + k] } }
        b.put(first, 8)
        if hasShape { shape(&b, p) }
        for s in sections {
            b.put(s.book, 4)
            var n = s.count
            while n >= 1 << width - 1 { b.put(1 << width - 1, width); n -= 1 << width - 1 }
            b.put(n, width)
        }
        var level = first
        for g in 0..<p.groupCount { for k in 0..<p.used where p.books[g * p.bands + k] != 0 {
            let l = p.levels[g * p.bands + k], c = AACTables.scales[l - level + 60]
            b.put(Int(c & 0xF_FFFF), Int(c >> 20)); level = l
        } }
        b.put(0, 3)
        let books = books, codes = books.codes.span, q = p.q.span
        for g in 0..<p.groupCount { for k in 0..<p.used {
            let i = g * p.bands + k, book = p.books[i]
            if book > 0 { numbers(&b, q, p.edges[i], p.edges[i + 1], book, codes, books.starts[book]) }
        } }
    }
    private static func numbers(_ b: inout BitWriter, _ q: borrowing Span<Int32>, _ from: Int, _ to: Int, _ book: Int, _ codes: borrowing Span<UInt32>, _ start: Int) {
        let base = bases[book], n = book < 5 ? 4 : 2, isSigned = !hasSigns(book), less = isSigned ? base / 2 : 0
        var i = from
        while i < to {
            var index = 0, signs = 0, count = 0
            for l in 0..<n {
                let v = Int(q[i &+ l])
                if isSigned { index = index &* base &+ v &+ less; continue }
                index = index &* base &+ min(abs(v), 16)
                if v != 0 { signs = signs &<< 1 | (v < 0 ? 1 : 0); count &+= 1 }
            }
            let c = codes[start &+ index]
            b.put(Int(c & 0xF_FFFF), Int(c &>> 20)); b.put(signs, count)
            if book == 11 {
                for l in 0..<2 {
                    let v = Int(q[i &+ l].magnitude)
                    if v < 16 { continue }
                    // As many ones as it has bits after the fifth, and these.
                    let more = Int.bitWidth &- 1 &- v.leadingZeroBitCount &- 4
                    b.put((1 &<< more &- 1) &<< 1, more &+ 1); b.put(v, more &+ 4)
                }
            }
            i &+= n
        }
    }
    /// Chooses the books: bands next to each other that have the same one say it only once.
    private static func divide(_ p: inout Part) -> [(book: Int, count: Int)] {
        var sections: [(book: Int, count: Int)] = []
        let books = books, lengths = books.lengths.span, q = p.q.span, start = p.kind == 2 ? 7 : 9
        for g in 0..<p.groupCount where p.used > 0 {
            var costs = InlineArray<12, Int>(repeating: 0), from = [InlineArray<12, Int8>]()
            for k in 0..<p.used {
                let i = g * p.bands + k
                var bits = InlineArray<12, Int>(repeating: 1 << 20)
                count(q, p.edges[i], p.edges[i + 1], lengths, books.starts, p.levels[i] < 0, &bits)
                var best = 0
                for b in 1..<12 where costs[b] < costs[best] { best = b }
                var way = InlineArray<12, Int8>(repeating: 0)
                let new = costs[best] + start
                for b in 0..<12 { if k > 0, costs[b] <= new { way[b] = Int8(b) } else { way[b] = Int8(best); costs[b] = new }; costs[b] += bits[b] }
                from.append(way)
            }
            var b = 0
            for k in 1..<12 where costs[k] < costs[b] { b = k }
            for k in (0..<p.used).reversed() { p.books[g * p.bands + k] = b; b = Int(from[k][b]) }
            // Bands without numbers in a book that has some have to have a level too.
            for k in 0..<p.used {
                let book = p.books[g * p.bands + k]
                if k > 0, sections[sections.count - 1].book == book { sections[sections.count - 1].count += 1 } else { sections.append((book, 1)) }
            }
        }
        var last = -1
        for g in (0..<p.groupCount).reversed() { for k in (0..<p.used).reversed() { let i = g * p.bands + k; if p.levels[i] >= 0, p.books[i] > 0 { last = p.levels[i] } } }
        for g in 0..<p.groupCount { for k in 0..<p.used { let i = g * p.bands + k; if p.books[i] > 0 { if p.levels[i] < 0 { p.levels[i] = max(last, 0) }; last = p.levels[i] } } }
        return sections
    }
    /// How many bits a band takes in each book.
    private static func count(_ q: borrowing Span<Int32>, _ from: Int, _ to: Int, _ lengths: borrowing Span<UInt8>, _ starts: [Int], _ isEmpty: Bool, _ bits: inout InlineArray<12, Int>) {
        if isEmpty {
            bits[0] = 0
            for b in 1..<11 { bits[b] = 1 + (to - from) / (b < 5 ? 4 : 2) * Int(lengths[starts[b] + (hasSigns(b) ? 0 : b < 5 ? 40 : 40)]) }
            return
        }
        var most: Int32 = 0
        for i in from..<to { most = max(most, abs(q[i])) }
        // The level costs some, about three.
        if most == 0 { bits[0] = 0 }
        for b in 1...11 where most < Int32(bases[b] / (hasSigns(b) ? 1 : 2) + (hasSigns(b) ? 0 : 1)) || b == 11 {
            // A book for far larger numbers is never the best.
            if b > 6, b < 11, most * 6 < bases[b] { continue }
            let base = bases[b], less = hasSigns(b) ? 0 : base / 2, start = starts[b]
            var sum = 3, i = from
            if b < 5 {
                while i < to {
                    let v = SIMD4(q[i], q[i &+ 1], q[i &+ 2], q[i &+ 3]), w = less > 0 ? v &+ 1 : v.greater(0 &- v)
                    sum &+= Int(lengths[start &+ Int((w &* SIMD4(27, 9, 3, 1)).wrappedSum())]); i &+= 4
                }
            } else {
                while i < to {
                    var x = Int(q[i]), y = Int(q[i &+ 1])
                    if less > 0 { x += less; y += less } else { x = abs(x); y = abs(y) }
                    if b == 11 {
                        for v in [x, y] where v > 15 { sum &+= 2 &* (Int.bitWidth &- 1 &- v.leadingZeroBitCount) &- 3 }
                        x = min(x, 16); y = min(y, 16)
                    }
                    sum &+= Int(lengths[start &+ x &* base &+ y]); i &+= 2
                }
            }
            bits[b] = sum
        }
    }
}

extension AACSettings {
    init(rate: Int, channels: Int) {
        let i = Self.rates.indices.min { abs(Self.rates[$0] - rate) < abs(Self.rates[$1] - rate) } ?? 4
        self.rate = rate; self.channels = channels; rateIndex = i; layout = channels == 8 ? 7 : channels
    }
    /// How files of films say it.
    var bytes: [UInt8] {
        var b = BitWriter()
        b.put(2, 5)
        if Self.rates[rateIndex] == rate { b.put(rateIndex, 4) } else { b.put(15, 4); b.put(rate, 24) }
        b.put(layout, 4); b.put(0, 3); b.align()
        return b.bytes
    }
}
