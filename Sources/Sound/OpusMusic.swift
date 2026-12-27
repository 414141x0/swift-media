// Sound/OpusMusic.swift
// The half of Opus that is for music, and for the high tones of speech. The spectrum is cut in bands: how loud each is comes first, then its
// shape, as pulses on a sphere.

import MediaBits

/// 2 to the power of `x`.
private func power(_ x: Float) -> Float {
    let n = x.rounded(), r = Double(x - n) * 0.6931471805599453
    if n < -120 { return 0 }
    let s = 1 + r * (1 + r * (0.5 + r * (1 / 6 + r * (1 / 24 + r * (1 / 120 + r / 720)))))
    return Float(sign: .plus, exponent: Int(min(n, 126)), significand: 1) * Float(s)
}
/// Sine and cosine of `x * π / 2`, for up to a half.
private func turn(_ x: Float) -> (sine: Float, cosine: Float) {
    let a = x * (.pi / 2), q = a * a
    return (a * (1 - q / 6 * (1 - q / 20 * (1 - q / 42 * (1 - q / 72)))), 1 - q / 2 * (1 - q / 12 * (1 - q / 30 * (1 - q / 56 * (1 - q / 90)))))
}
@inline(__always) private func bits(of x: Int) -> Int { Int.bitWidth - x.leadingZeroBitCount }
/// `a * b / 2¹⁵`, as numbers of 16 bits do it.
@inline(__always) private func part(_ a: Int, _ b: Int) -> Int { (16384 + a * b) >> 15 }
@inline(__always) private func noise(_ seed: UInt32) -> UInt32 { 1_664_525 &* seed &+ 1_013_904_223 }

extension MutableSpan where Element == Float {
    @_lifetime(self: copy self) fileprivate mutating func multiply(_ at: Int, _ n: Int, by g: Float) {
        var b = mutableBytes, i = 0
        while i &+ 8 <= n { let o = (at &+ i) &* 4; b.storeBytes(of: b.bytes.load(fromByteOffset: o, as: SIMD8<Float>.self) * g, toByteOffset: o, as: SIMD8<Float>.self); i &+= 8 }
        while i < n { let o = (at &+ i) &* 4; b.storeBytes(of: b.bytes.load(fromByteOffset: o, as: Float.self) * g, toByteOffset: o, as: Float.self); i &+= 1 }
    }
}

/// Numbers that are the same for all decoders, but aren't in the format's text.
private final class Shapes: Sendable {
    /// In how many ways a number of pulses can lie, for up to 14 of either of both and up to 179 of the other.
    let ways: [UInt32]
    /// How a block begins. Its end is the same in reverse.
    let window: [Float]
    static let width = 180
    static let shared = Shapes()

    init() {
        var u = [UInt32](repeating: 0, count: 15 * Self.width)
        u[0] = 1
        for n in 1..<15 { for k in 1..<Self.width { u[n * Self.width + k] = u[(n - 1) * Self.width + k] &+ u[n * Self.width + k - 1] &+ u[(n - 1) * Self.width + k - 1] } }
        ways = u
        window = (0..<120).map { let s = sineAndCosine(.pi / 2 * (Double($0) + 0.5) / 120).sine; return Float(sineAndCosine(.pi / 2 * s * s).sine) }
    }
    @inline(__always) static func ways(_ u: borrowing Span<UInt32>, _ n: Int, _ k: Int) -> UInt32 { n < k ? u[n &* width &+ k] : u[k &* width &+ n] }
}

/// Music of one or two channels, at 48 kHz.
struct MusicDecoder: ~Copyable {
    private typealias T = MusicTables
    /// Something for each band, or for each band of both channels.
    private typealias Each<V> = InlineArray<21, V>
    private typealias Both<V> = InlineArray<42, V>

    private let channels: Int, shapes = Shapes.shared
    private var by120 = MixedTransform(size: 120), by240 = MixedTransform(size: 240), by480 = MixedTransform(size: 480), by960 = MixedTransform(size: 960)

    // What the next frame needs of the last ones.
    private var energy = Both<Float>(repeating: 0), before = Both<Float>(repeating: -28), older = Both<Float>(repeating: -28)
    private var seed: UInt32 = 0, tone: (Float, Float) = (0, 0)
    /// The last samples of each channel, which are followed by the new ones, and where these begin. It has room for many.
    private var past: [Float], here = Self.memory
    private var tails: [Float]
    /// The filter that makes a tone clearer: how long its waves are, how much of it there is, and which of three.
    private struct Comb { var period = 15, gain: Float = 0, kind = 0 }
    private var comb = Comb(), lastComb = Comb()

    // What the bands of a frame share.
    /// Both spectra, both once more for bands to borrow from, and room for a band.
    private var values: [Float]
    private var spread = 0, intensity = 0, left = 0
    private static let borrowed = 1920, room = 1920 + 1600, room2 = 1920 + 1600 + 176

    static let memory = 1024, span = 8 * 1024

    init(channels: Int) {
        self.channels = channels
        past = [Float](repeating: 0, count: channels * Self.span); tails = [Float](repeating: 0, count: channels * 120)
        values = [Float](repeating: 0, count: Self.room2 + 176)
    }
    mutating func reset() {
        energy = Both(repeating: 0); before = Both(repeating: -28); older = before
        seed = 0; tone = (0, 0); comb = Comb(); lastComb = comb
        for i in past.indices { past[i] = 0 }
        for i in tails.indices { tails[i] = 0 }
    }

    /// Decodes a frame of `120 << scale` samples. Channel `c` comes to `at + c * far`.
    /// - Parameters:
    ///   - bands: Those that are here. The lower ones can be left to speech.
    @_lifetime(b: copy b)
    mutating func decode(_ b: inout RangeBits, bands: Range<Int>, coded: Int, scale: Int, into out: inout MutableSpan<Float>, _ at: Int, _ far: Int) {
        let n = 120 << scale, edges = T.bands, total = b.end * 8
        if coded == 1 { for i in 0..<21 { energy[i] = max(energy[i], energy[21 + i]) } }

        let isSilent = b.used >= total ? true : b.used == 1 ? b.flag(15) : false
        if isSilent { b.finish() }
        var next = Comb()
        if bands.lowerBound == 0, b.used + 16 <= total, b.flag(1) {
            let octave = b.number(below: 6)
            next.period = 16 << octave + b.bits(4 + octave) - 1
            next.gain = 0.09375 * Float(b.bits(3) + 1)
            if b.used + 2 <= total { next.kind = b.symbol([2, 1, 0], bits: 2) }
        }
        // A sudden sound is cut in short blocks.
        let isSudden = scale > 0 && b.used + 3 <= total ? b.flag(3) : false
        let blocks = isSudden ? 1 << scale : 1
        let isAlone = b.used + 3 <= total ? b.flag(3) : false
        readEnergy(&b, bands, coded, scale, isAlone)
        let changes = Self.readChanges(&b, bands, scale, isSudden)
        spread = b.used + 4 <= total ? b.symbol([25, 23, 2, 0], bits: 5) : 2

        // How many bits each band gets.
        var most = Each<Int>(repeating: 0), extra = Each<Int>(repeating: 0)
        for i in 0..<21 { most[i] = ((Int(T.mostBits[21 * (2 * scale + coded - 1) + i]) + 64) * coded * (edges[i + 1] - edges[i]) << scale) >> 2 }
        var eighths = total * 8, chance = 6
        for i in bands {
            let width = (coded * (edges[i + 1] - edges[i])) << scale, step = min(width * 8, max(48, width))
            var c = chance
            while b.usedEighths + c * 8 < eighths, extra[i] < most[i], b.flag(UInt32(c)) { extra[i] += step; eighths -= step; c = 1 }
            if extra[i] > 0 { chance = max(2, chance - 1) }
        }
        let trim = b.usedEighths + 48 <= eighths ? b.symbol([126, 124, 119, 109, 87, 41, 19, 9, 4, 2, 0], bits: 7) : 5
        eighths = total * 8 - b.usedEighths - 1
        let canFill = isSudden && scale >= 2 && eighths >= (scale + 2) * 8
        if canFill { eighths -= 8 }
        var share = share(&b, bands, coded, scale, extra, most, trim, eighths)

        for i in bands where share.fine[i] > 0 {
            for c in 0..<coded { energy[21 * c + i] += (Float(b.bits(share.fine[i])) + 0.5) * power(Float(-share.fine[i])) - 0.5 }
        }
        var all: [Float] = []
        swap(&all, &values)
        var x = all.mutableSpan
        for c in 0..<coded {
            for i in 0..<edges[bands.lowerBound] << scale { x[c * 960 + i] = 0 }
            for i in edges[bands.upperBound] << scale..<n { x[c * 960 + i] = 0 }
        }
        let filled = readShapes(&b, &x, bands, coded, scale, blocks, &share, changes, total * 8 - (canFill ? 8 : 0))
        let isFilled = canFill && b.bits(1) != 0
        // What is left goes to the bands that lost most by rounding.
        var rest = total - b.used
        for isLater in [false, true] {
            for i in bands where rest >= coded && share.fine[i] < 8 && share.isLater[i] == isLater {
                for c in 0..<coded { energy[21 * c + i] += (Float(b.bits(1)) - 0.5) * power(Float(-share.fine[i] - 1)); rest -= 1 }
            }
        }
        if isFilled { fill(&x, bands, coded, scale, filled, share.bits) }
        if isSilent { for i in 0..<21 * coded { energy[i] = -28 } }
        for c in 0..<coded {
            for i in bands {
                let g = isSilent ? 0 : power(min(energy[21 * c + i] + Self.usual[i], 32))
                x.multiply(c * 960 + edges[i] << scale, (edges[i + 1] - edges[i]) << scale, by: g)
            }
        }
        if channels == 2, coded == 1 { for i in 0..<n { x[960 + i] = x[i] } }
        if channels == 1, coded == 2 { for i in 0..<n { x[i] = 0.5 * (x[i] + x[960 + i]) } }

        if here + n > Self.span {
            var p = past.mutableSpan
            for c in 0..<channels { for i in 0..<Self.memory { p[c * Self.span + i] = p[c * Self.span + here - Self.memory + i] } }
            here = Self.memory
        }
        for c in 0..<channels {
            let start = c * Self.span + here
            for i in 0..<blocks { synthesize(x.span, c, i, blocks, n, start) }
            sharpen(start, 120, lastComb, comb)
            if scale > 0 { sharpen(start + 120, n - 120, comb, next) }
            // High tones were made louder before, so that they last.
            // Four at a time: each needs those before it, multiplied once more with each step.
            let p = past.span.bytes, k: Float = 0.85000610, steps = SIMD4(k, k * k, k * k * k, k * k * k * k)
            var t = c == 0 ? tone.0 : tone.1
            for i in stride(from: 0, to: n, by: 4) {
                var v = p.load(fromByteOffset: (start &+ i) &* 4, as: SIMD4<Float>.self)
                v += SIMD4(0, v[0], v[1], v[2]) * k
                v += SIMD4(0, 0, v[0], v[1]) * (k * k)
                v += steps * t
                t = v[3]
                for l in 0..<4 { out[at &+ c &* far &+ i &+ l] = v[l] * (1 / 32768) }
            }
            if c == 0 { tone.0 = t } else { tone.1 = t }
        }
        here += n
        swap(&all, &values)
        lastComb = scale > 0 ? next : comb; comb = next

        if coded == 1 { for i in 0..<21 { energy[21 + i] = energy[i] } }
        if isSudden { for i in 0..<42 { before[i] = min(before[i], energy[i]) } } else { older = before; before = energy }
        for i in 0..<42 where !bands.contains(i % 21) { energy[i] = 0; before[i] = -28; older[i] = -28 }
        seed = b.state
    }

    /// How loud each band usually is.
    private static let usual: [Float] = [6.4375, 6.25, 5.75, 5.3125, 5.0625, 4.8125, 4.5, 4.375, 4.875, 4.6875, 4.5625, 4.4375, 4.875, 4.625, 4.3125, 4.5, 4.375, 4.625, 4.75, 4.4375, 3.75]

    // MARK: How loud the bands are

    @_lifetime(b: copy b)
    private mutating func readEnergy(_ b: inout RangeBits, _ bands: Range<Int>, _ coded: Int, _ scale: Int, _ isAlone: Bool) {
        let fromBefore: Float = isAlone ? 0 : [29440, 26112, 21248, 16384][scale] / 32768, fromBelow: Float = isAlone ? 4915 / 32768 : [30147, 22282, 12124, 6554][scale] / 32768
        let total = b.end * 8, model = 42 * (2 * scale + (isAlone ? 1 : 0))
        var below: (Float, Float) = (0, 0)
        for i in bands {
            for c in 0..<coded {
                let room = total - b.used
                let q: Float
                if room >= 15 { q = Float(Self.readStep(&b, Int(Self.models[model + 2 * min(i, 20)]) << 7, Int(Self.models[model + 2 * min(i, 20) + 1]) << 6)) }
                else if room >= 2 { let v = b.symbol([2, 1, 0], bits: 2); q = Float(v >> 1 ^ -(v & 1)) }
                else if room >= 1 { q = b.flag(1) ? -1 : 0 } else { q = -1 }
                let p = c == 0 ? below.0 : below.1
                energy[21 * c + i] = fromBefore * max(energy[21 * c + i], -9) + p + q
                if c == 0 { below.0 = p + q - fromBelow * q } else { below.1 = p + q - fromBelow * q }
            }
        }
    }
    /// A number that is the less likely the larger it is. The first two say how likely 0 is, and how much less the next one is.
    @_lifetime(b: copy b)
    private static func readStep(_ b: inout RangeBits, _ zero: Int, _ decay: Int) -> Int {
        let at = b.find(in: 32768)
        var size = zero, low = 0, v = 0
        if at >= size {
            v = 1; low = size
            size = ((32768 - 32 - size) * (16384 - decay)) >> 15 + 1
            while size > 1, at >= low + 2 * size { size *= 2; low += size; size = ((size - 2) * decay) >> 15 + 1; v += 1 }
            if size <= 1 { let d = (at - low) >> 1; v += d; low += 2 * d }
            if at < low + size { v = -v } else { low += size }
        }
        b.take(low, min(low + size, 32768), in: 32768)
        return v
    }
    private static let models: [UInt8] = [
        72, 127, 65, 129, 66, 128, 65, 128, 64, 128, 62, 128, 64, 128, 64, 128, 92, 78, 92, 79, 92, 78, 90, 79, 116, 41, 115, 40, 114, 40, 132, 26, 132, 26, 145, 17, 161, 12,
        176, 10, 177, 11, 24, 179, 48, 138, 54, 135, 54, 132, 53, 134, 56, 133, 55, 132, 55, 132, 61, 114, 70, 96, 74, 88, 75, 88, 87, 74, 89, 66, 91, 67, 100, 59, 108, 50,
        120, 40, 122, 37, 97, 43, 78, 50, 83, 78, 84, 81, 88, 75, 86, 74, 87, 71, 90, 73, 93, 74, 93, 74, 109, 40, 114, 36, 117, 34, 117, 34, 143, 17, 145, 18, 146, 19, 162,
        12, 165, 10, 178, 7, 189, 6, 190, 8, 177, 9, 23, 178, 54, 115, 63, 102, 66, 98, 69, 99, 74, 89, 71, 91, 73, 91, 78, 89, 86, 80, 92, 66, 93, 64, 102, 59, 103, 60, 104,
        60, 117, 52, 123, 44, 138, 35, 133, 31, 97, 38, 77, 45, 61, 90, 93, 60, 105, 42, 107, 41, 110, 45, 116, 38, 113, 38, 112, 38, 124, 26, 132, 27, 136, 19, 140, 20, 155,
        14, 159, 16, 158, 18, 170, 13, 177, 10, 187, 8, 192, 6, 175, 9, 159, 10, 21, 178, 59, 110, 71, 86, 75, 85, 84, 83, 91, 66, 88, 73, 87, 72, 92, 75, 98, 72, 105, 58, 107,
        54, 115, 52, 114, 55, 112, 56, 129, 51, 132, 40, 150, 33, 140, 29, 98, 35, 77, 42, 42, 121, 96, 66, 108, 43, 111, 40, 117, 44, 123, 32, 120, 36, 119, 33, 127, 33, 134,
        34, 139, 21, 147, 23, 152, 20, 158, 25, 154, 26, 166, 21, 173, 16, 184, 13, 184, 10, 150, 13, 139, 15, 22, 178, 63, 114, 74, 82, 84, 83, 92, 82, 103, 62, 96, 72, 96, 67,
        101, 73, 107, 72, 113, 55, 118, 52, 125, 52, 118, 52, 117, 55, 135, 49, 137, 39, 157, 32, 145, 29, 97, 33, 77, 40,
    ]

    /// Whether a band is finer in time or in tone than the others of the frame, and by how much.
    @_lifetime(b: copy b)
    private static func readChanges(_ b: inout RangeBits, _ bands: Range<Int>, _ scale: Int, _ isSudden: Bool) -> Each<Int> {
        let table = [0, -1, 0, -1, 0, -1, 0, -1, 0, -1, 0, -2, 1, 0, 1, -1, 0, -2, 0, -3, 2, 0, 1, -1, 0, -2, 0, -3, 3, 0, 1, -1]
        var all = Each<Int>(repeating: 0), total = b.end * 8, chance = isSudden ? 2 : 4, now = 0, any = 0
        let hasMore = scale > 0 && b.used + chance + 1 <= total, at = 8 * scale + (isSudden ? 4 : 0)
        if hasMore { total -= 1 }
        for i in bands {
            if b.used + chance <= total { if b.flag(UInt32(chance)) { now ^= 1 }; any |= now }
            all[i] = now
            chance = isSudden ? 4 : 5
        }
        let more = hasMore && table[at + any] != table[at + 2 + any] && b.flag(1) ? 2 : 0
        for i in bands { all[i] = table[at + more + all[i]] }
        return all
    }

    // MARK: How the bits are given out

    /// Eighths of bits for the shapes, bits for how loud, and which bands get one more of those last.
    private struct Share { var bits = Each<Int>(repeating: 0), fine = Each<Int>(repeating: 0), isLater = Each<Bool>(repeating: false), last = 0, balance = 0, isApart = false }

    @_lifetime(b: copy b)
    private mutating func share(
        _ b: inout RangeBits, _ bands: Range<Int>, _ coded: Int, _ scale: Int, _ extra: Each<Int>, _ most: Each<Int>, _ trim: Int, _ all: Int
    ) -> Share {
        let edges = T.bands, start = bands.lowerBound, end = bands.upperBound, floor = coded * 8
        let costs = [0, 8, 13, 16, 19, 21, 23, 24, 26, 27, 28, 29, 30, 31, 32, 32, 33, 34, 34, 35, 36, 36, 37, 37]
        var total = max(all, 0), skipStart = start
        let forSkip = total >= 8 ? 8 : 0
        total -= forSkip
        var forIntensity = 0, forApart = 0
        if coded == 2 {
            forIntensity = costs[end - start]
            if forIntensity > total { forIntensity = 0 } else { total -= forIntensity; forApart = total >= 8 ? 8 : 0; total -= forApart }
        }
        var least = Each<Int>(repeating: 0), lean = Each<Int>(repeating: 0)
        for i in bands {
            let w = edges[i + 1] - edges[i]
            least[i] = max(floor, (3 * w << (scale + 3)) >> 4)
            lean[i] = (coded * w * (trim - 5 - scale) * (end - i - 1) * (1 << (scale + 3))) >> 6
            if w << scale == 1 { lean[i] -= floor }
        }
        func amount(_ row: Int, _ i: Int) -> Int {
            let v = (coded * (edges[i + 1] - edges[i]) * T.shares[row * 21 + i] << scale) >> 2
            return v > 0 ? max(0, v + lean[i]) : v
        }
        /// What all bands need, if those at the end that get too little get only the least.
        func sum(_ of: (Int) -> Int) -> Int {
            var s = 0, isDone = false
            for i in bands.reversed() {
                let v = of(i)
                if v >= least[i] || isDone { isDone = true; s += min(v, most[i]) } else if v >= floor { s += floor }
            }
            return s
        }
        var low = 1, high = 10
        while low <= high { let m = (low + high) / 2; if sum({ amount(m, $0) + extra[$0] }) > total { high = m - 1 } else { low = m + 1 } }
        high = low; low -= 1
        var first = Each<Int>(repeating: 0), second = Each<Int>(repeating: 0)
        for i in bands {
            first[i] = amount(low, i) + (low > 0 ? extra[i] : 0)
            var s = high >= 11 ? most[i] : amount(high, i)
            if high >= 11, s > 0 { s = max(0, s + lean[i]) }
            if extra[i] > 0 { skipStart = i }
            second[i] = max(0, s + extra[i] - first[i])
        }
        low = 0; high = 64
        for _ in 0..<6 { let m = (low + high) / 2; if sum({ first[$0] + (m * second[$0]) >> 6 }) > total { high = m } else { low = m } }
        var o = Share(), used = 0, isDone = false
        for i in bands.reversed() {
            var v = first[i] + (low * second[i]) >> 6
            if v < least[i], !isDone { v = v >= floor ? floor : 0 } else { isDone = true }
            o.bits[i] = min(v, most[i])
            used += o.bits[i]
        }
        // The highest bands can be left out.
        var last = end
        while true {
            let j = last - 1
            if j <= skipStart { total += forSkip; break }
            let left = total - used, w = edges[last] - edges[start], each = left / w, rest = max(left - w * each - (edges[j] - edges[start]), 0)
            var here = o.bits[j] + each * (edges[last] - edges[j]) + rest
            if here >= max(least[j], floor + 8) {
                if b.flag(1) { break }
                used += 8; here -= 8
            }
            used -= o.bits[j] + forIntensity
            if forIntensity > 0 { forIntensity = costs[j - start] }
            used += forIntensity
            o.bits[j] = here >= floor ? floor : 0
            used += o.bits[j]
            last -= 1
        }
        intensity = forIntensity > 0 ? start + b.number(below: last + 1 - start) : 0
        if intensity <= start { total += forApart; forApart = 0 }
        o.isApart = forApart > 0 && b.flag(1)
        var left = total - used
        let each = left / (edges[last] - edges[start])
        left -= (edges[last] - edges[start]) * each
        for i in start..<last { o.bits[i] += each * (edges[i + 1] - edges[i]) }
        for i in start..<last { let v = min(left, edges[i + 1] - edges[i]); o.bits[i] += v; left -= v }

        var balance = 0
        for i in start..<last {
            let n = (edges[i + 1] - edges[i]) << scale
            o.bits[i] += balance
            var over = 0
            if n > 1 {
                over = max(o.bits[i] - most[i], 0)
                o.bits[i] -= over
                let d = coded * n + (coded == 2 && n > 2 && !o.isApart && i < intensity ? 1 : 0), cost = d * (T.logarithms[i] + scale << 3)
                var offset = cost >> 1 - d * 21
                if n == 2 { offset += d * 2 }
                if o.bits[i] + offset < d * 2 << 3 { offset += cost >> 2 } else if o.bits[i] + offset < d * 3 << 3 { offset += cost >> 3 }
                var f = max(0, (o.bits[i] + offset + d << 2) / (d << 3))
                if coded * f > o.bits[i] >> 3 { f = o.bits[i] >> (coded + 2) }
                f = min(f, 8)
                o.fine[i] = f
                o.isLater[i] = f * (d << 3) >= o.bits[i] + offset
                o.bits[i] -= (coded * f) << 3
            } else {
                over = max(0, o.bits[i] - coded << 3)
                o.bits[i] -= over
                o.isLater[i] = true
            }
            if over > 0 {
                let f = min(over >> (coded + 2), 8 - o.fine[i]), v = (f * coded) << 3
                o.fine[i] += f
                o.isLater[i] = v >= over - balance
                over -= v
            }
            balance = over
        }
        o.balance = balance; o.last = last
        for i in last..<end { o.fine[i] = o.bits[i] >> (coded + 2); o.bits[i] = 0; o.isLater[i] = o.fine[i] < 1 }
        return o
    }

    // MARK: The shapes of the bands

    /// Which short blocks of each band have something in them.
    @_lifetime(b: copy b)
    private mutating func readShapes(
        _ b: inout RangeBits, _ x: inout MutableSpan<Float>, _ bands: Range<Int>, _ coded: Int, _ scale: Int, _ blocks: Int, _ share: inout Share, _ changes: Each<Int>, _ total: Int
    ) -> Both<UInt32> {
        let edges = T.bands, start = bands.lowerBound, norm = Self.borrowed, norm2 = norm + 800
        var filled = Both<UInt32>(repeating: 0), from = 0, canMove = true, balance = share.balance, isApart = share.isApart
        for i in bands {
            let at = edges[i] << scale, n = edges[i + 1] << scale - at, used = b.usedEighths
            if i != start { balance -= used }
            left = total - used - 1
            var bits = 0
            if i < share.last { bits = max(0, min(16383, min(left + 1, share.bits[i] + balance / min(3, share.last - i)))) }
            if at - n >= edges[start] << scale || i == start + 1, canMove || from == 0 { from = i }
            if i == start + 1 {
                // The second band can be wider than the first one, from which it borrows.
                let first = edges[start] << scale, n1 = at - first
                if n > n1 { for k in 0..<n - n1 { x[norm + first + n1 + k] = x[norm + first + 2 * n1 - n + k]; x[norm2 + first + n1 + k] = x[norm2 + first + 2 * n1 - n + k] } }
            }
            var lowband = -1, m = UInt32(1) << UInt32(blocks) - 1, s = m
            if from != 0, spread != 3 || blocks > 1 || changes[i] < 0 {
                lowband = max(edges[start] << scale, edges[from] << scale - n)
                var a = from - 1, e = from
                while edges[a] << scale > lowband { a -= 1 }
                while e < i, edges[e] << scale < lowband + n { e += 1 }
                m = 0; s = 0
                for k in a..<max(e, a + 1) { m |= filled[2 * k]; s |= filled[2 * k + 1] }
            }
            if isApart, i == intensity { isApart = false; for j in edges[start] << scale..<at { x[norm + j] = 0.5 * (x[norm + j] + x[norm2 + j]) } }
            let fold = lowband < 0 ? -1 : norm + lowband
            if isApart {
                m = band(&b, &x, i, at, n, bits / 2, blocks, fold, scale, norm + at, 1, m, changes[i])
                s = band(&b, &x, i, 960 + at, n, bits / 2, blocks, lowband < 0 ? -1 : norm2 + lowband, scale, norm2 + at, 1, s, changes[i])
            } else if coded == 2 {
                m = pair(&b, &x, i, at, 960 + at, n, bits, blocks, fold, scale, norm + at, m | s, changes[i]); s = m
            } else { m = band(&b, &x, i, at, n, bits, blocks, fold, scale, norm + at, 1, m | s, changes[i]); s = m }
            filled[2 * i] = m; filled[2 * i + 1] = s
            balance += share.bits[i] + used
            canMove = bits > n << 3
        }
        return filled
    }

    /// One channel of a band.
    /// - Parameters:
    ///   - fold: Where a band lies that is borrowed from if there are too few bits, or -1.
    ///   - keep: Where this one is kept for others to borrow, or -1.
    ///   - filled: Which blocks of what is borrowed have something in them.
    @_lifetime(b: copy b)
    private mutating func band(
        _ b: inout RangeBits, _ x: inout MutableSpan<Float>, _ i: Int, _ at: Int, _ n: Int, _ bits: Int, _ blocks: Int, _ fold: Int, _ scale: Int, _ keep: Int,
        _ gain: Float, _ filled: UInt32, _ change: Int
    ) -> UInt32 {
        if n == 1 { readSign(&b, &x, at); if keep >= 0 { x[keep] = x[at] }; return 1 }
        var fold = fold, filled = filled, blocks = blocks, size = n / blocks, change = change
        let isLong = blocks == 1, joined = max(change, 0)
        if fold >= 0, joined > 0 || size & 1 == 0 && change < 0 || blocks > 1 { for j in 0..<n { x[Self.room + j] = x[fold + j] }; fold = Self.room }
        for k in 0..<joined {
            if fold >= 0 { Self.mix(&x, fold, n >> k, 1 << k) }
            func half(_ v: UInt32) -> UInt32 { (v & 3 != 0 ? 1 : 0) | (v & 12 != 0 ? 2 : 0) }
            filled = half(filled & 15) | half(filled >> 4) << 2
        }
        blocks >>= joined; size <<= joined
        var cuts = 0
        while size & 1 == 0, change < 0 {
            if fold >= 0 { Self.mix(&x, fold, size, blocks) }
            filled |= filled << UInt32(blocks)
            blocks <<= 1; size >>= 1; cuts += 1; change += 1
        }
        if blocks > 1, fold >= 0 { Self.sort(&x, fold, size >> joined, blocks << joined, isLong, back: false) }
        var m = split(&b, &x, i, at, n, bits, blocks, fold, scale, gain, filled)
        if blocks > 1 { Self.sort(&x, at, size >> joined, blocks << joined, isLong, back: true) }
        for _ in 0..<cuts { blocks >>= 1; size <<= 1; m |= m >> UInt32(blocks); Self.mix(&x, at, size, blocks) }
        for k in 0..<joined {
            var o: UInt32 = 0
            for j in 0..<4 where m >> UInt32(j) & 1 != 0 { o |= 3 << UInt32(2 * j) }
            m = o
            Self.mix(&x, at, n >> k, 1 << k)
        }
        blocks <<= joined
        if keep >= 0 { let g = Float(n).squareRoot(); for j in 0..<n { x[keep + j] = g * x[at + j] } }
        return m & (1 << UInt32(blocks) - 1)
    }
    @_lifetime(b: copy b)
    private mutating func readSign(_ b: inout RangeBits, _ x: inout MutableSpan<Float>, _ at: Int) {
        var isMinus = false
        if left >= 8 { isMinus = b.bits(1) != 0; left -= 8 }
        x[at] = isMinus ? -1 : 1
    }

    /// How two halves, or two channels, share what a band has: as an angle, and what follows from it.
    private struct Angle { var isInverted = false, first: Float = 0, second: Float = 0, delta = 0, value = 0, cost = 0 }
    @_lifetime(b: copy b)
    private static func readAngle(
        _ b: inout RangeBits, _ i: Int, _ n: Int, _ bits: inout Int, _ blocks: Int, _ blocks0: Int, _ scale: Int, _ filled: inout UInt32, isPair: Bool = false, intensity: Int = 0, left: Int = 0
    ) -> Angle {
        let cap = T.logarithms[i] + scale * 8, offset = cap >> 1 - (isPair && n == 2 ? 16 : 4), start = b.usedEighths
        // How many angles there are.
        let places = 2 * n - 1 - (isPair && n == 2 ? 1 : 0), each = min(64, min(bits - cap - 32, (bits + places * offset) / places))
        var q = each < 4 ? 1 : ([16384, 17866, 19483, 21247, 23170, 25267, 27554, 30048][each & 7] >> (14 - each >> 3) + 1) & ~1
        if isPair, i >= intensity { q = 1 }
        var a = Angle(), v = 0
        if q != 1 {
            if isPair, n > 2 {
                let h = q / 2, all = 3 * (h + 1) + h, f = b.find(in: all)
                v = f < 3 * (h + 1) ? f / 3 : f - 2 * (h + 1)
                b.take(v <= h ? 3 * v : v - 1 - h + (h + 1) * 3, v <= h ? 3 * (v + 1) : v - h + (h + 1) * 3, in: all)
            } else if blocks0 > 1 || isPair { v = b.number(below: q + 1) } else {
                let h = q >> 1, all = (h + 1) * (h + 1), f = b.find(in: all)
                func root(_ v: Int) -> Int { Int(Double(v).squareRoot()) }
                if f < (h * (h + 1)) >> 1 { v = (root(8 * f + 1) - 1) >> 1; let l = (v * (v + 1)) >> 1; b.take(l, l + v + 1, in: all) }
                else { v = (2 * (q + 1) - root(8 * (all - f - 1) + 1)) >> 1; let l = all - ((q + 1 - v) * (q + 2 - v)) >> 1; b.take(l, l + q + 1 - v, in: all) }
            }
            v = v * 16384 / q
        } else if isPair, bits > 16, left > 16 { a.isInverted = b.flag(2) }
        a.cost = b.usedEighths - start
        bits -= a.cost
        a.value = v
        let low = UInt32(1) << UInt32(blocks) - 1
        if v == 0 { a.first = 32767 / 32768; filled &= low; a.delta = -16384 }
        else if v == 16384 { a.second = 32767 / 32768; filled &= low << UInt32(blocks); a.delta = 16384 }
        else {
            func cosine(_ x: Int) -> Int { let s = (4096 + x * x) >> 13; return 1 + 32767 - s + part(s, -7651 + part(s, 8277 + part(-626, s))) }
            func tangent(_ s: Int, _ c: Int) -> Int {
                let ls = bitsIn(s), lc = bitsIn(c), s = s << (15 - ls), c = c << (15 - lc)
                return (ls - lc) << 11 + part(s, part(s, -2597) + 7932) - part(c, part(c, -2597) + 7932)
            }
            func bitsIn(_ x: Int) -> Int { Int.bitWidth - x.leadingZeroBitCount }
            let c = cosine(v), s = cosine(16384 - v)
            a.first = Float(c) / 32768; a.second = Float(s) / 32768
            a.delta = part((n - 1) << 7, tangent(s, c))
        }
        return a
    }

    /// Both channels of a band, as their middle and their side.
    @_lifetime(b: copy b)
    private mutating func pair(
        _ b: inout RangeBits, _ x: inout MutableSpan<Float>, _ i: Int, _ at: Int, _ at2: Int, _ n: Int, _ bits: Int, _ blocks: Int, _ fold: Int, _ scale: Int, _ keep: Int,
        _ filled: UInt32, _ change: Int
    ) -> UInt32 {
        if n == 1 { readSign(&b, &x, at); readSign(&b, &x, at2); if keep >= 0 { x[keep] = x[at] }; return 1 }
        var bits = bits, mask = filled, m: UInt32
        let a = Self.readAngle(&b, i, n, &bits, blocks, blocks, scale, &mask, isPair: true, intensity: intensity, left: left)
        if n == 2 {
            // The side is at a right angle to the middle, so that a bit is enough for it.
            let side = a.value != 0 && a.value != 16384 ? 8 : 0
            left -= a.cost + side
            let (p, q) = a.value > 8192 ? (at2, at) : (at, at2), sign: Float = side > 0 && b.bits(1) != 0 ? -1 : 1
            m = band(&b, &x, i, p, 2, bits - side, blocks, fold, scale, keep, 1, filled, change)
            x[q] = -sign * x[p + 1]; x[q + 1] = sign * x[p]
            for k in 0..<2 { let u = a.first * x[at + k], v = a.second * x[at2 + k]; x[at + k] = u - v; x[at2 + k] = u + v }
        } else {
            var first = max(0, min(bits, (bits - a.delta) / 2)), second = bits - first
            left -= a.cost
            let before = left
            if first >= second {
                m = band(&b, &x, i, at, n, first, blocks, fold, scale, keep, 1, mask, change)
                let rest = first - (before - left)
                if rest > 24, a.value != 0 { second += rest - 24 }
                m |= band(&b, &x, i, at2, n, second, blocks, -1, scale, -1, a.second, mask >> UInt32(blocks), change)
            } else {
                m = band(&b, &x, i, at2, n, second, blocks, -1, scale, -1, a.second, mask >> UInt32(blocks), change)
                let rest = second - (before - left)
                if rest > 24, a.value != 16384 { first += rest - 24 }
                m |= band(&b, &x, i, at, n, first, blocks, fold, scale, keep, 1, mask, change)
            }
            var both: Float = 0, side: Float = 0
            for j in 0..<n { both += x[at + j] * x[at2 + j]; side += x[at2 + j] * x[at2 + j] }
            both *= a.first
            let l = a.first * a.first + side - 2 * both, r = a.first * a.first + side + 2 * both
            if l < 6e-4 || r < 6e-4 { for j in 0..<n { x[at2 + j] = x[at + j] } } else {
                let gl = 1 / l.squareRoot(), gr = 1 / r.squareRoot()
                for j in 0..<n { let u = a.first * x[at + j], v = x[at2 + j]; x[at + j] = gl * (u - v); x[at2 + j] = gr * (u + v) }
            }
        }
        if a.isInverted { for j in 0..<n { x[at2 + j] = -x[at2 + j] } }
        return m
    }

    /// A band, or half of it as long as there are more bits than one piece can use.
    @_lifetime(b: copy b)
    private mutating func split(
        _ b: inout RangeBits, _ x: inout MutableSpan<Float>, _ i: Int, _ at: Int, _ n: Int, _ bits: Int, _ blocks: Int, _ fold: Int, _ scale: Int, _ gain: Float, _ filled: UInt32
    ) -> UInt32 {
        let costs = T.costs, row = T.costsAt[(scale + 1) * 21 + i], last = Int(costs[row])
        if scale >= 0, n > 2, bits > Int(costs[row + last]) + 12 {
            let n = n / 2, scale = scale - 1, blocks0 = blocks, blocks = (blocks + 1) / 2
            var bits = bits, mask = blocks0 == 1 ? filled & 1 | filled << 1 : filled
            var a = Self.readAngle(&b, i, n, &bits, blocks, blocks0, scale, &mask)
            if blocks0 > 1, a.value & 0x3FFF != 0 {
                // More for the half that hides less of what is wrong.
                if a.value > 8192 { a.delta -= a.delta >> (4 - scale) } else { a.delta = min(0, a.delta + (n * 8) >> (5 - scale)) }
            }
            var first = max(0, min(bits, (bits - a.delta) / 2)), second = bits - first
            left -= a.cost
            let before = left, fold2 = fold < 0 ? -1 : fold + n, up = UInt32(blocks0 >> 1)
            var m: UInt32
            if first >= second {
                m = split(&b, &x, i, at, n, first, blocks, fold, scale, gain * a.first, mask)
                let rest = first - (before - left)
                if rest > 24, a.value != 0 { second += rest - 24 }
                m |= split(&b, &x, i, at + n, n, second, blocks, fold2, scale, gain * a.second, mask >> UInt32(blocks)) << up
            } else {
                m = split(&b, &x, i, at + n, n, second, blocks, fold2, scale, gain * a.second, mask >> UInt32(blocks)) << up
                let rest = second - (before - left)
                if rest > 24, a.value != 16384 { first += rest - 24 }
                m |= split(&b, &x, i, at, n, first, blocks, fold, scale, gain * a.first, mask)
            }
            return m
        }
        // The number of pulses that needs most nearly these bits.
        var low = 0, high = last
        for _ in 0..<6 { let m = (low + high + 1) / 2; if Int(costs[row + m]) >= bits - 1 { high = m } else { low = m } }
        var q = bits - 1 - (low == 0 ? -1 : Int(costs[row + low])) <= Int(costs[row + high]) - (bits - 1) ? low : high
        func cost(_ q: Int) -> Int { q == 0 ? 0 : Int(costs[row + q]) + 1 }
        left -= cost(q)
        while left < 0, q > 0 { left += cost(q); q -= 1; left -= cost(q) }
        if q > 0 { return Self.readPulses(&b, &x, at, n, q < 8 ? q : (8 + q & 7) << (q >> 3 - 1), blocks, gain, spread, shapes) }

        let all = UInt32(1) << UInt32(blocks) - 1, mask = filled & all
        if mask == 0 { for j in at..<at + n { x[j] = 0 }; return 0 }
        if fold < 0 { for j in at..<at + n { seed = noise(seed); x[j] = Float(Int32(bitPattern: seed) >> 20) } }
        else { for j in 0..<n { seed = noise(seed); x[at + j] = x[fold + j] + (seed & 0x8000 != 0 ? 1 / 256 : -1 / 256) } }
        Self.normalize(&x, at, n, gain)
        return fold < 0 ? all : mask
    }
    private static func normalize(_ x: inout MutableSpan<Float>, _ at: Int, _ n: Int, _ gain: Float) {
        var e: Float = 1e-15
        for j in at..<at + n { e += x[j] * x[j] }
        x.multiply(at, n, by: gain / e.squareRoot())
    }

    /// Pulses, of which each way to lie on `n` places has a number.
    @_lifetime(b: copy b)
    private static func readPulses(
        _ b: inout RangeBits, _ x: inout MutableSpan<Float>, _ at: Int, _ n: Int, _ pulses: Int, _ blocks: Int, _ gain: Float, _ spread: Int, _ shapes: Shapes
    ) -> UInt32 {
        let all = shapes.ways, u = all.span
        @inline(__always) func ways(_ n: Int, _ k: Int) -> UInt32 { Shapes.ways(u, n, k) }
        var i = UInt32(truncatingIfNeeded: b.number(below: Int(ways(n, pulses) &+ ways(n, pulses + 1)))), k = pulses, length: Float = 0, places = n, to = at
        while places > 2, k > 0 {
            let above = ways(places, k + 1), isMinus = i >= above
            if isMinus { i &-= above }
            let before = k
            var p = ways(places, k)
            while p > i { k -= 1; p = ways(places, k) }
            i &-= p
            let v = Float(isMinus ? k - before : before - k)
            x[to] = v; length += v * v
            to += 1; places -= 1
        }
        while places > 2 { x[to] = 0; to += 1; places -= 1 }
        let two = UInt32(2 * k + 1), isMinus = i >= two
        if isMinus { i -= two }
        let before = k
        k = Int(i + 1) >> 1
        if k > 0 { i -= UInt32(2 * k - 1) }
        let v = Float(isMinus ? k - before : before - k), w = Float(i != 0 ? -k : k)
        x[to] = v; x[to + 1] = w
        length += v * v + w * w

        var mask: UInt32 = 1
        if blocks > 1 { let size = n / blocks; mask = 0; for j in 0..<n where x[at + j] != 0 { mask |= 1 << UInt32(j / size) } }
        x.multiply(at, n, by: gain / length.squareRoot())
        if 2 * pulses < n, spread != 0 { smear(&x, at, n, blocks, pulses, spread) }
        return mask
    }
    /// Turns neighbours a little into each other, so that a few pulses don't sound like tones.
    private static func smear(_ x: inout MutableSpan<Float>, _ at: Int, _ n: Int, _ blocks: Int, _ pulses: Int, _ spread: Int) {
        let g = Float(n) / Float(n + (spread == 1 ? 15 : spread == 2 ? 10 : 5) * pulses), t = turn(g * g / 2)
        var far = 0
        if n >= 8 * blocks { far = 1; while (far * far + far) * blocks + blocks >> 2 < n { far += 1 } }
        let size = n / blocks
        for b in 0..<blocks {
            if far > 0 { rotate(&x, at + b * size, size, far, t.sine, t.cosine) }
            rotate(&x, at + b * size, size, 1, t.cosine, t.sine)
        }
    }
    private static func rotate(_ x: inout MutableSpan<Float>, _ at: Int, _ n: Int, _ far: Int, _ c: Float, _ s: Float) {
        for i in at..<max(at + n - far, at) { let a = x[i], b = x[i &+ far]; x[i &+ far] = c * b + s * a; x[i] = c * a - s * b }
        for i in stride(from: at + n - 2 * far - 1, through: at, by: -1) { let a = x[i], b = x[i &+ far]; x[i &+ far] = c * b + s * a; x[i] = c * a - s * b }
    }
    /// The sum and the difference of neighbours, for each of `far` that lie between each other.
    private static func mix(_ x: inout MutableSpan<Float>, _ at: Int, _ n: Int, _ far: Int) {
        for i in 0..<far { for j in 0..<n / 2 {
            let p = at &+ far &* 2 &* j &+ i, a = x[p] * 0.70710678, b = x[p &+ far] * 0.70710678
            x[p] = a + b; x[p &+ far] = a - b
        } }
    }
    /// Puts the numbers of each block next to each other, or back between those of the others.
    private static func sort(_ x: inout MutableSpan<Float>, _ at: Int, _ n: Int, _ blocks: Int, _ isLong: Bool, back: Bool) {
        // By how often the sign changes in each.
        let order = [1, 0, 3, 0, 2, 1, 7, 0, 4, 3, 6, 1, 5, 2, 15, 0, 8, 7, 12, 3, 11, 4, 14, 1, 9, 6, 13, 2, 10, 5]
        for i in 0..<blocks {
            let o = isLong ? order[blocks - 2 + i] : i
            for j in 0..<n { let p = at + j * blocks + i, q = o * n + j; if back { x[room2 + p - at] = x[at + q] } else { x[room2 + q] = x[p] } }
        }
        for j in 0..<n * blocks { x[at + j] = x[room2 + j] }
    }

    /// Fills short blocks in which a band has nothing with a little noise, so that no holes are heard.
    private func fill(_ x: inout MutableSpan<Float>, _ bands: Range<Int>, _ coded: Int, _ scale: Int, _ filled: Both<UInt32>, _ bits: Each<Int>) {
        let edges = T.bands
        var seed = seed
        for i in bands {
            let n = edges[i + 1] - edges[i], most = 0.5 * power(-0.125 * Float((1 + bits[i]) / (n << scale))), each = 1 / Float(n << scale).squareRoot()
            for c in 0..<coded {
                var a = before[21 * c + i], o = older[21 * c + i]
                if coded == 1 { a = max(a, before[21 + i]); o = max(o, older[21 + i]) }
                let r = min(most, 2 * power(-max(0, energy[21 * c + i] - min(a, o))) * (scale == 3 ? 1.41421356 : 1)) * each, at = c * 960 + edges[i] << scale
                var isChanged = false
                for k in 0..<1 << scale where filled[2 * i + c] >> UInt32(k) & 1 == 0 {
                    for j in 0..<n { seed = noise(seed); x[at + j << scale + k] = seed & 0x8000 != 0 ? r : -r }
                    isChanged = true
                }
                if isChanged { Self.normalize(&x, at, n << scale, 1) }
            }
        }
    }

    // MARK: From frequencies to samples

    /// One block of a frame. Those next to it overlap with it by 120 samples.
    private mutating func synthesize(_ x: borrowing Span<Float>, _ c: Int, _ block: Int, _ blocks: Int, _ n: Int, _ to: Int) {
        var y = InlineArray<960, Float>(repeating: 0)
        let n = n / blocks, from = c * 960 + block
        switch n {
        case 120: by120.run(x, from: from, far: blocks, to: &y)
        case 240: by240.run(x, from: from, far: blocks, to: &y)
        case 480: by480.run(x, from: from, far: blocks, to: &y)
        default: by960.run(x, from: from, far: blocks, to: &y)
        }
        let window = shapes.window, w = window.span, v = y.span
        var o = past.mutableSpan, t = tails.mutableSpan
        let at = to + block * n, tail = c * 120
        for i in 0..<60 {
            o[at &+ i] = t[tail &+ i] + w[i] * v[n &- 60 &+ i]
            o[at &+ 60 &+ i] = t[tail &+ 60 &+ i] - w[60 &+ i] * v[n &- 1 &- i]
            t[tail &+ i] = -w[119 &- i] * v[59 &- i]
            t[tail &+ 60 &+ i] = -w[59 &- i] * v[i]
        }
        for i in 120..<max(n, 120) { o[at &+ i] = -v[n &+ 59 &- i] }
    }
    @inline(__always) private static func eight(_ x: RawSpan, _ i: Int) -> SIMD8<Float> { x.load(fromByteOffset: i &* 4, as: SIMD8<Float>.self) }
    /// Adds what was a wave before, from one strength to another.
    private mutating func sharpen(_ at: Int, _ n: Int, _ a: Comb, _ b: Comb) {
        if a.gain == 0, b.gain == 0 { return }
        let gains: [Float] = [0.306640625, 0.2170410156, 0.1296386719, 0.4638671875, 0.2680664062, 0, 0.7998046875, 0.1000976562, 0], w = shapes.window
        let a0 = a.gain * gains[3 * a.kind], a1 = a.gain * gains[3 * a.kind + 1], a2 = a.gain * gains[3 * a.kind + 2]
        let b0 = b.gain * gains[3 * b.kind], b1 = b.gain * gains[3 * b.kind + 1], b2 = b.gain * gains[3 * b.kind + 2], ta = max(a.period, 15), tb = max(b.period, 15)
        var x = past.mutableSpan
        for i in 0..<120 {
            let f = w[i] * w[i], p = at + i - ta, q = at + i - tb
            let old = a0 * x[p] + a1 * (x[p - 1] + x[p + 1]) + a2 * (x[p - 2] + x[p + 2])
            let new = b0 * x[q] + b1 * (x[q - 1] + x[q + 1]) + b2 * (x[q - 2] + x[q + 2])
            x[at + i] += (1 - f) * old + f * new
        }
        if b.gain == 0 { return }
        // Waves are longer than eight samples, so that what is read is always done.
        var y = x.mutableBytes
        for i in stride(from: 120, to: n, by: 8) {
            let q = at &+ i &- tb
            let v = Self.eight(y.bytes, at &+ i) + Self.eight(y.bytes, q) * b0 + (Self.eight(y.bytes, q &- 1) + Self.eight(y.bytes, q &+ 1)) * b1
                + (Self.eight(y.bytes, q &- 2) + Self.eight(y.bytes, q &+ 2)) * b2
            y.storeBytes(of: v, toByteOffset: (at &+ i) &* 4, as: SIMD8<Float>.self)
        }
    }
}
