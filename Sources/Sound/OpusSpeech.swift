// Sound/OpusSpeech.swift
// The half of Opus that is for speech. All of it is counted in whole numbers, so that each decoder gets the same samples.

/// `a * b / 65536`, which is what most of it is made of.
@inline(__always) private func scaled(_ a: Int32, _ b: Int32) -> Int32 { Int32(truncatingIfNeeded: (Int64(a) &* Int64(b)) &>> 16) }
/// `a * b / 2³²`.
@inline(__always) private func high(_ a: Int32, _ b: Int32) -> Int32 { Int32(truncatingIfNeeded: (Int64(a) &* Int64(b)) &>> 32) }
@inline(__always) private func rounded(_ a: Int32, _ n: Int32) -> Int32 { (a &>> (n &- 1) &+ 1) &>> 1 }
@inline(__always) private func short(_ a: Int32) -> Int32 { min(max(a, -32768), 32767) }
@inline(__always) private func noise(_ seed: Int32) -> Int32 { 907_633_515 &+ seed &* 196_314_165 }
private func shifted(_ a: Int32, _ left: Int32) -> Int32 {
    left < 0 ? -left < 32 ? a >> -left : 0 : min(max(a, Int32.min >> left), Int32.max >> left) << left
}
/// `2^bits / b`, as exact as the format wants it.
private func inverse(_ b: Int32, _ bits: Int32) -> Int32 {
    let room = Int32(b.magnitude.leadingZeroBitCount) - 1, n = b << room, i = (Int32.max >> 2) / (n >> 16)
    return shifted(i << 16 &+ scaled((1 << 29 &- scaled(n, Int32(Int16(truncatingIfNeeded: i)))) << 3, i), room + bits - 61)
}
/// `a * 2^16 / b`.
private func quotient(_ a: Int32, _ b: Int32) -> Int32 {
    let ra = Int32(a.magnitude.leadingZeroBitCount) - 1, rb = Int32(b.magnitude.leadingZeroBitCount) - 1, n = b << rb, i = (Int32.max >> 2) / (n >> 16)
    let first = scaled(a << ra, i), rest = a << ra &- high(n, first) << 3
    return shifted(first &+ scaled(rest, i), rb - ra + 16 - 29)
}
private func squareRoot(_ x: Int32) -> Int32 {
    if x <= 0 { return 0 }
    let z = x.leadingZeroBitCount, part = Int32((z < 24 ? UInt32(x) >> UInt32(24 - z) : UInt32(x) << UInt32(z - 24)) & 127)
    let y: Int32 = (z & 1 != 0 ? 32768 : 46214) >> Int32(z / 2)
    return y + scaled(y, 213 * part)
}
/// 2 to the power of `x / 128`.
private func power(_ x: Int32) -> Int32 {
    if x < 0 { return 0 }
    let out = Int32(1) << (x >> 7), f = x & 127, bent = f + scaled(f * (128 - f), -174)
    return x < 2048 ? out + (out * bent) >> 7 : out + (out >> 7) * bent
}

/// 16 coefficients of a filter that foretells each sample from those before.
private typealias Taps = SIMD16<Int32>
/// The spectrum of a frame, as places of lines.
private typealias Lines = InlineArray<16, Int32>

/// Speech of one channel at 8, 12 or 16 kHz.
private struct SpeechChannel {
    var rate = 0, parts = 4
    var isActive = InlineArray<3, Bool>(repeating: false), hasSpare = InlineArray<3, Bool>(repeating: false)
    /// Frames that this packet had so far.
    var frame = 0
    var up = Upsampler()

    // What the next frame needs of the last one.
    var gainIndex: Int32 = 10, gain: Int32 = 65536, isFirst = true
    private var before = Lines(repeating: 0), state = Taps.zero, heard = InlineArray<480, Int16>(repeating: 0)
    private var codedKind = 0, codedLag = 0

    // What a frame says.
    private var kind = 0, isLoud = 0, gains = InlineArray<4, Int32>(repeating: 0), line = InlineArray<17, Int32>(repeating: 0), between: Int32 = 4
    private var lag = 0, contour = 0, book = 0, taps = InlineArray<4, Int>(repeating: 0), voiceScale = 0, seed: Int32 = 0

    var partLength: Int { 5 * rate }
    var length: Int { parts * partLength }
    private var order: Int { rate == 16 ? 16 : 10 }

    mutating func prepare(rate: Int, parts: Int) {
        self.parts = parts
        if self.rate != rate { self.rate = rate; up = Upsampler(rate); forget() }
    }
    mutating func forget() {
        isFirst = true; gainIndex = 10; state = .zero
        for i in heard.indices { heard[i] = 0 }
    }

    /// How much a frame depends on the one before: `isNext` if there was one in the same packet, and `isScaled` if the voice can have been lost.
    @_lifetime(b: copy b)
    mutating func read(_ b: inout RangeBits, isActive: Bool, isNext: Bool, isScaled: Bool) {
        typealias T = SpeechTables
        let k = isActive ? b.symbol(T.typeActive) + 2 : b.symbol(T.typeQuiet)
        kind = k >> 1; isLoud = k & 1
        gains[0] = Int32(isNext ? b.symbol(T.gainStep) : b.symbol(T.gain, 8 * kind) << 3)
        if !isNext { gains[0] += Int32(b.symbol(T.even8)) }
        for i in 1..<parts { gains[i] = Int32(b.symbol(T.gainStep)) }

        let isWide = rate == 16, n = order
        let first = b.symbol(isWide ? T.linesBook : T.linesLowBook, 32 * (kind >> 1))
        line[0] = Int32(first)
        for i in 0..<n {
            let select = Int((isWide ? T.linesSelect : T.linesLowSelect)[(first * n + i) / 2]) >> (4 * (i & 1) + 1) & 7
            var v = b.symbol(isWide ? T.linesRest : T.linesLowRest, 9 * select)
            if v == 0 { v -= b.symbol(T.further) } else if v == 8 { v += b.symbol(T.further) }
            line[i + 1] = Int32(v - 4)
        }
        between = parts == 4 ? Int32(b.symbol(T.between)) : 4
        if kind == 2 {
            let step = isNext && codedKind == 2 ? b.symbol(T.lagStep) : 0
            if step > 0 { lag = codedLag + step - 9 } else { lag = b.symbol(T.lag) * (rate / 2); lag += b.symbol(rate == 16 ? T.even8 : rate == 12 ? T.even6 : T.even4) }
            codedLag = lag
            contour = b.symbol(rate == 8 ? parts == 4 ? T.contourNarrow : T.contourShortNarrow : parts == 4 ? T.contour : T.contourShort)
            book = b.symbol(T.voiceBook)
            for i in 0..<parts { taps[i] = b.symbol(T.voice, 8 * (1 << book - 1)) }
            voiceScale = isScaled ? b.symbol(T.voiceScale) : 0
        }
        codedKind = kind
        seed = Int32(b.symbol(T.even4))
    }

    /// What isn't foretold: a few pulses for each 16 samples.
    @_lifetime(b: copy b)
    func pulses(_ b: inout RangeBits, _ out: inout InlineArray<320, Int32>) {
        typealias T = SpeechTables
        let level = b.symbol(T.rateLevel, 9 * (kind >> 1)), n = (length + 15) / 16
        var sums = InlineArray<20, Int>(repeating: 0), lows = InlineArray<20, Int>(repeating: 0)
        for i in 0..<n {
            sums[i] = b.symbol(T.pulses, 18 * level)
            while sums[i] == 17 { lows[i] += 1; sums[i] = b.symbol(T.pulses, 18 * 9 + (lows[i] == 10 ? 1 : 0)) }
        }
        for i in 0..<n where sums[i] > 0 { Self.split(&b, &out, i * 16, 16, sums[i]) }
        for i in 0..<n where lows[i] > 0 {
            for k in i * 16..<i * 16 + 16 { for _ in 0..<lows[i] { out[k] = out[k] << 1 + Int32(b.symbol(T.lowest)) } }
        }
        let signs = 7 * (isLoud + kind << 1)
        for i in 0..<n where sums[i] > 0 || lows[i] > 0 {
            let share = T.signs[signs + min(sums[i] & 31, 6)]
            for k in i * 16..<i * 16 + 16 where out[k] > 0 { if !b.flag(share: share) { out[k] = -out[k] } }
        }
    }
    @_lifetime(b: copy b)
    private static func split(_ b: inout RangeBits, _ out: inout InlineArray<320, Int32>, _ at: Int, _ n: Int, _ sum: Int) {
        if sum == 0 { return }
        if n == 1 { out[at] = Int32(sum); return }
        typealias T = SpeechTables
        let a = b.symbol(n == 16 ? T.halves16 : n == 8 ? T.halves8 : n == 4 ? T.halves4 : T.halves2, Int(T.halvesAt[sum]))
        split(&b, &out, at, n / 2, a); split(&b, &out, at + n / 2, n / 2, sum - a)
    }

    /// The places of the lines, from which the filter is made.
    private func decodedLines() -> Lines {
        typealias T = SpeechTables
        let n = order, isWide = rate == 16, first = Int(line[0]), book = isWide ? T.lines : T.linesLow, predict = isWide ? T.linesPredict : T.linesLowPredict
        let select = isWide ? T.linesSelect : T.linesLowSelect, apart = isWide ? T.linesApart : T.linesLowApart, step: Int32 = isWide ? 9830 : 11796
        var out = Lines(repeating: 0), rest = Lines(repeating: 0), last: Int32 = 0
        for i in 0..<n { out[i] = Int32(book[first * n + i]) << 7 }
        for i in (0..<n).reversed() {
            let set = Int(select[(first * n + i) / 2]) >> (4 * (i & 1)) & 1, p = (last * Int32(predict[i + set * (n - 1)])) >> 8
            let v = line[i + 1] << 10
            last = p + scaled(v > 0 ? v - 102 : v < 0 ? v + 102 : 0, step)
            rest[i] = last
        }
        // Lines that are close to each other are more exact.
        var weights = Lines(repeating: 0)
        for i in 0..<n {
            let below = max(out[i] - (i > 0 ? out[i - 1] : 0), 1), above = max((i < n - 1 ? out[i + 1] : 32768) - out[i], 1)
            weights[i] = squareRoot(min((1 << 17) / below + (1 << 17) / above, 32767) << 16)
        }
        for i in 0..<n { out[i] = min(max(out[i] + (rest[i] << 14) / weights[i], 0), 32767) }

        // They have to stay apart from each other.
        for _ in 0..<20 {
            var worst = out[0] - apart[0], at = 0
            for i in 1...n { let d = (i < n ? out[i] : 32768) - out[i - 1] - apart[i]; if d < worst { worst = d; at = i } }
            if worst >= 0 { return out }
            if at == 0 { out[0] = apart[0] } else if at == n { out[n - 1] = 32768 - apart[n] } else {
                var low = apart[at] >> 1, up = 32768 - apart[at] >> 1
                for k in 0..<at { low += apart[k] }
                for k in at + 1...n { up -= apart[k] }
                let middle = rounded(out[at - 1] + out[at], 1)
                // The limits can be the wrong way round.
                let center = low > up ? middle > low ? low : middle < up ? up : middle : middle > up ? up : middle < low ? low : middle
                out[at - 1] = center - apart[at] >> 1
                out[at] = out[at - 1] + apart[at]
            }
        }
        for i in 1..<n { let v = out[i]; var k = i; while k > 0, out[k - 1] > v { out[k] = out[k - 1]; k -= 1 }; out[k] = v }
        out[0] = max(out[0], apart[0])
        for i in 1..<n { out[i] = max(out[i], min(out[i - 1] + apart[i], 32767)) }
        out[n - 1] = min(out[n - 1], 32768 - apart[n])
        for i in (0..<n - 1).reversed() { out[i] = min(out[i], out[i + 1] - apart[i + 1]) }
        return out
    }

    /// The filter that has these lines.
    private static func filter(_ lines: Lines, _ n: Int) -> Taps {
        let cosines = SpeechTables.cosines, half = n / 2
        // An order in which less is lost.
        let order = n == 16 ? [0, 15, 8, 7, 4, 11, 12, 3, 2, 13, 10, 5, 6, 9, 14, 1] : [0, 9, 6, 3, 4, 5, 8, 1, 2, 7]
        var c = Lines(repeating: 0)
        for k in 0..<n {
            let i = Int(lines[k] >> 8), f = lines[k] & 255, v = cosines[i]
            c[order[k]] = rounded(v << 8 + (cosines[i + 1] - v) * f, 4)
        }
        func product(_ start: Int) -> InlineArray<9, Int32> {
            func times(_ a: Int32, _ b: Int32) -> Int32 { Int32(truncatingIfNeeded: ((Int64(a) &* Int64(b)) &>> 15 &+ 1) &>> 1) }
            var o = InlineArray<9, Int32>(repeating: 0)
            o[0] = 65536; o[1] = -c[start]
            for k in 1..<half {
                let f = c[start + 2 * k]
                o[k + 1] = o[k - 1] << 1 &- times(f, o[k])
                for i in stride(from: k, to: 1, by: -1) { o[i] = o[i] &+ o[i - 2] &- times(f, o[i - 1]) }
                o[1] = o[1] &- f
            }
            return o
        }
        let p = product(0), q = product(1)
        var a = Taps.zero
        for k in 0..<half {
            let s = p[k + 1] &+ p[k], d = q[k + 1] &- q[k]
            a[k] = 0 &- d &- s; a[n - 1 - k] = d &- s
        }
        var tries = 0
        while tries < 10 {
            var most: Int32 = 0, at = 0
            for k in 0..<n where Int32(truncatingIfNeeded: a[k].magnitude) > most { most = Int32(truncatingIfNeeded: a[k].magnitude); at = k }
            most = rounded(most, 5)
            if most <= 32767 { break }
            most = min(most, 163_838)
            narrow(&a, n, 65470 - ((most - 32767) << 14) / ((most * Int32(at + 1)) >> 2))
            tries += 1
        }
        var out = Taps.zero
        for k in 0..<n { out[k] = tries == 10 ? short(rounded(a[k], 5)) : Int32(Int16(truncatingIfNeeded: rounded(a[k], 5))); if tries == 10 { a[k] = out[k] << 5 } }
        for i in 0..<16 {
            if isStable(out, n) { break }
            narrow(&a, n, 65536 - Int32(2) << Int32(i))
            for k in 0..<n { out[k] = Int32(Int16(truncatingIfNeeded: rounded(a[k], 5))) }
        }
        return out
    }
    /// Makes the filter weaker, the more the older the samples are.
    private static func narrow(_ a: inout Taps, _ n: Int, _ by: Int32) {
        var c = by
        for i in 0..<n { a[i] = scaled(a[i], c); c = c &+ rounded(c &* (by &- 65536), 16) }
    }
    /// Whether what comes out of the filter doesn't become louder and louder.
    private static func isStable(_ taps: Taps, _ n: Int) -> Bool {
        let limit: Int32 = 16_773_022
        if taps.wrappedSum() >= 4096 { return false }
        var a = taps &<< 12, gain: Int32 = 1 << 30
        for k in (0..<n).reversed() {
            if a[k] > limit || a[k] < -limit { return false }
            let r = 0 &- a[k] << 7, m = 1 << 30 &- high(r, r)
            gain = high(gain, m) << 2
            if k == 0 { break }
            let bits = Int32(32 - m.leadingZeroBitCount), i = inverse(m, bits + 30), old = a
            for j in 0..<k {
                let t = ((Int64(old[k - 1 - j]) * Int64(r)) >> 30 + 1) >> 1
                let d = old[j].subtractingReportingOverflow(Int32(truncatingIfNeeded: t))
                let v = Int64(d.overflow ? old[j] < 0 ? .min : .max : d.partialValue) * Int64(i), w = (v >> Int64(bits - 1) + 1) >> 1
                guard let s = Int32(exactly: w) else { return false }
                a[j] = s
            }
        }
        return gain >= 107_374
    }

    /// The samples of a frame, from the third place of `out` on.
    mutating func decode(_ pulses: InlineArray<320, Int32>, isNext: Bool, _ out: inout InlineArray<322, Int16>) {
        typealias T = SpeechTables
        let n = order, size = partLength, memory = 20 * rate
        let now = decodedLines()
        var filters = (Self.filter(now, n), Self.filter(now, n))
        if isFirst { between = 4 }
        if between < 4 {
            var mixed = now
            for i in 0..<n { mixed[i] = before[i] + (between * (now[i] - before[i])) >> 2 }
            filters.0 = Self.filter(mixed, n)
        }
        before = now

        var excitement = InlineArray<320, Int32>(repeating: 0), random = seed
        let offset = T.offsets[(kind >> 1) * 2 + isLoud] << 4
        for i in 0..<length {
            random = noise(random)
            var e = pulses[i] << 14
            e += (e > 0 ? -1280 : e < 0 ? 1280 : 0) + offset
            excitement[i] = random < 0 ? -e : e
            random = random &+ pulses[i]
        }
        let contours = rate == 8 ? parts == 4 ? T.lagsNarrow : T.lagsShortNarrow : parts == 4 ? T.lags : T.lagsShort, wide = contours.count / parts
        var voice = InlineArray<640, Int32>(repeating: 0), at = memory
        for k in 0..<parts {
            if k == 0, !isNext { gainIndex = max(gains[0], gainIndex - 16) } else {
                let g = gains[k] - 4, double = 8 + gainIndex
                gainIndex += g > double ? g << 1 - double : g
            }
            gainIndex = min(max(gainIndex, 0), 63)
            let g = power(min(scaled(1_907_825, gainIndex) + 2090, 3967)), taps = k < 2 ? filters.0 : filters.1
            var inverted = inverse(g, 47), change: Int32 = 65536
            if g != gain {
                change = quotient(gain, g)
                for i in 0..<16 { state[i] = scaled(change, state[i]) }
                gain = g
            }
            if kind == 2 {
                let l = min(max(2 * rate + lag + Int(contours[k * wide + contour]), 2 * rate), 18 * rate)
                if k == 0 || k == 2 && between < 4 {
                    // What was heard before, without what its filter foretold.
                    if k == 2 { for i in 0..<2 * size { heard[memory + i] = out[2 + i] } } else { inverted = scaled(inverted, T.voiceScales[voiceScale]) << 2 }
                    for i in memory - l - 2..<memory {
                        var s: Int32 = 0
                        for j in 0..<n { s = s &+ Int32(heard[k * size + i - 1 - j]) &* taps[j] }
                        voice[at - memory + i] = scaled(inverted, short(rounded(Int32(heard[k * size + i]) << 12 &- s, 12)))
                    }
                } else if change != 65536 { for i in at - l - 2..<at { voice[i] = scaled(change, voice[i]) } }
                let v = 5 * (8 * (1 << book - 1) + self.taps[k]), b = T.voiceTaps
                let b0 = Int32(b[v]) << 7, b1 = Int32(b[v + 1]) << 7, b2 = Int32(b[v + 2]) << 7, b3 = Int32(b[v + 3]) << 7, b4 = Int32(b[v + 4]) << 7
                for i in at..<at + size {
                    let j = i - l
                    let p = 2 &+ scaled(voice[j + 2], b0) &+ scaled(voice[j + 1], b1) &+ scaled(voice[j], b2) &+ scaled(voice[j - 1], b3) &+ scaled(voice[j - 2], b4)
                    let e = excitement[k * size + i - at] &+ p << 1
                    excitement[k * size + i - at] = e
                    voice[i] = e << 1
                }
            }
            at += size
            // The newest sample is the first of the state.
            let loud = g >> 6, start = Int32(n / 2), low = SIMD16<Int32>(repeating: 0xFFFF)
            for i in k * size..<k * size + size {
                let p = (state &>> 16) &* taps &+ ((state & low) &* taps) &>> 16
                let s = excitement[i] &+ (start &+ p.wrappedSum()) << 4
                state = SIMD16(lowHalf: SIMD8(lowHalf: SIMD4(s, state[0], state[1], state[2]), highHalf: SIMD4(state[3], state[4], state[5], state[6])),
                    highHalf: SIMD8(lowHalf: SIMD4(state[7], state[8], state[9], state[10]), highHalf: SIMD4(state[11], state[12], state[13], state[14])))
                out[2 + i] = Int16(truncatingIfNeeded: short(rounded(scaled(s, loud), 8)))
            }
        }
        for i in 0..<memory - length { heard[i] = heard[i + length] }
        for i in 0..<length { heard[memory - length + i] = out[2 + i] }
        isFirst = false
    }
}

/// From 8, 12 or 16 kHz to 48.
private struct Upsampler {
    private var rate = 0, delay = InlineArray<8, Int16>(repeating: 0), a = InlineArray<6, Int32>(repeating: 0), before = InlineArray<8, Int16>(repeating: 0)
    init() {}
    init(_ rate: Int) { self.rate = rate }

    /// Twice as many samples with two chains of filters that delay each frequency differently, and those in between from eight of these.
    mutating func run(_ x: InlineArray<322, Int16>, _ n: Int, _ out: inout MutableSpan<Float>, _ at: Int) {
        var twice = InlineArray<648, Int16>(repeating: 0)
        let late = rate == 16 ? 7 : rate == 12 ? 4 : 0
        for i in 0..<8 { twice[i] = before[i] }
        @inline(__always) func chain(_ v: Int32, _ k: Int, _ c0: Int32, _ c1: Int32, _ c2: Int32) -> Int16 {
            var d = scaled(v &- a[k], c0)
            let u = a[k] &+ d; a[k] = v &+ d
            d = scaled(u &- a[k + 1], c1)
            let w = a[k + 1] &+ d; a[k + 1] = u &+ d
            var y = w &- a[k + 2]
            y = y &+ scaled(y, c2)
            let z = a[k + 2] &+ y; a[k + 2] = w &+ y
            return Int16(truncatingIfNeeded: short(rounded(z, 10)))
        }
        for i in 0..<n {
            let v = Int32(i < late ? delay[i] : x[1 + i - late]) << 10
            twice[8 + 2 * i] = chain(v, 0, 1746, 14986, 39083 - 65536)
            twice[9 + 2 * i] = chain(v, 3, 6854, 25769, 55542 - 65536)
        }
        for i in 0..<late { delay[i] = x[1 + n - late + i] }
        for i in 0..<8 { before[i] = twice[2 * n + i] }
        let step = 2 * rate, c = SpeechTables.between12
        var p = 0, part = 0
        for i in 0..<n * 48 / rate {
            let f = part / 4 * 4, g = 44 - f
            var s = Int32(twice[p]) &* c[f] &+ Int32(twice[p + 1]) &* c[f + 1] &+ Int32(twice[p + 2]) &* c[f + 2] &+ Int32(twice[p + 3]) &* c[f + 3]
            s = s &+ Int32(twice[p + 4]) &* c[g + 3] &+ Int32(twice[p + 5]) &* c[g + 2] &+ Int32(twice[p + 6]) &* c[g + 1] &+ Int32(twice[p + 7]) &* c[g]
            out[at + i] = Float(short(rounded(s, 15))) * (1 / 32768)
            part += step
            while part >= 48 { part -= 48; p += 1 }
        }
    }
}

/// Speech of one or two channels.
struct SpeechDecoder: ~Copyable {
    private var middle = SpeechChannel(), side = SpeechChannel()
    /// How many channels the last packet had, and whether its side was left out.
    private var channels = 0, wasOnlyMiddle = false
    private var weights: (Int32, Int32) = (0, 0), lastMiddle: (Int16, Int16) = (0, 0), lastSide: (Int16, Int16) = (0, 0)

    /// After music there is nothing to go on with.
    mutating func reset() { middle = SpeechChannel(); side = SpeechChannel() }

    @_lifetime(b: copy b)
    private static func readWeights(_ b: inout RangeBits) -> (Int32, Int32) {
        typealias T = SpeechTables
        let n = b.symbol(T.middle)
        let a = (b.symbol(T.even3), b.symbol(T.even5)), c = (b.symbol(T.even3), b.symbol(T.even5))
        func weight(_ i: Int, _ step: Int) -> Int32 { let low = T.sides[i]; return low + scaled(T.sides[i + 1] - low, 6554) * Int32(2 * step + 1) }
        let first = weight(a.0 + 3 * (n / 5), a.1), second = weight(c.0 + 3 * (n % 5), c.1)
        return (first - second, second)
    }

    /// The next frame of a packet of `length` ms. Channel `c` comes to `at + c * far`.
    /// - Returns: How many samples each channel got.
    @_lifetime(b: copy b)
    mutating func decode(_ b: inout RangeBits, isNew: Bool, coded: Int, rate: Int, length: Int, into out: inout MutableSpan<Float>, _ at: Int, _ far: Int, _ outputs: Int) -> Int {
        let frames = max(length / 20, 1), parts = length == 10 ? 2 : 4
        if isNew { middle.frame = 0; side.frame = 0 }
        if coded > channels, coded == 2 { side = SpeechChannel() }
        let wasStereo = coded == 1 && channels == 2 && rate == middle.rate
        if isNew { middle.prepare(rate: rate, parts: parts); if coded == 2 { side.prepare(rate: rate, parts: parts) } }
        if coded == 2, channels == 1 { weights = (0, 0); lastSide = (0, 0); side.up = middle.up }
        channels = coded

        if isNew {
            var hasSpares = (false, false)
            for i in 0..<frames { middle.isActive[i] = b.flag(1) }
            hasSpares.0 = b.flag(1)
            if coded == 2 { for i in 0..<frames { side.isActive[i] = b.flag(1) }; hasSpares.1 = b.flag(1) }
            @_lifetime(b: copy b) func spares(_ has: Bool, _ b: inout RangeBits) -> Int { !has ? 0 : frames == 1 ? 1 : b.symbol(frames == 2 ? SpeechTables.two : SpeechTables.three) + 1 }
            let m = spares(hasSpares.0, &b), s = coded == 2 ? spares(hasSpares.1, &b) : 0
            for i in 0..<frames { middle.hasSpare[i] = m >> i & 1 != 0; side.hasSpare[i] = s >> i & 1 != 0 }
            // The last packet once more, in case that it was lost. Nobody loses packets in a file.
            for i in 0..<frames {
                if middle.hasSpare[i] {
                    if coded == 2 { _ = Self.readWeights(&b); if !side.hasSpare[i] { _ = b.symbol(SpeechTables.onlyMiddle) } }
                    let isNext = i > 0 && middle.hasSpare[i - 1]
                    middle.read(&b, isActive: true, isNext: isNext, isScaled: !isNext)
                    var none = InlineArray<320, Int32>(repeating: 0)
                    middle.pulses(&b, &none)
                }
                if side.hasSpare[i] {
                    let isNext = i > 0 && side.hasSpare[i - 1]
                    side.read(&b, isActive: true, isNext: isNext, isScaled: !isNext)
                    var none = InlineArray<320, Int32>(repeating: 0)
                    side.pulses(&b, &none)
                }
            }
        }
        var now: (Int32, Int32) = (0, 0), isOnlyMiddle = false
        if coded == 2 {
            now = Self.readWeights(&b)
            if !side.isActive[middle.frame] { isOnlyMiddle = b.symbol(SpeechTables.onlyMiddle) != 0 }
            if !isOnlyMiddle, wasOnlyMiddle { side.forget() }
        }
        var m = InlineArray<322, Int16>(repeating: 0), s = InlineArray<322, Int16>(repeating: 0)
        let frame = middle.frame, n = middle.length
        do {
            var pulses = InlineArray<320, Int32>(repeating: 0)
            middle.read(&b, isActive: middle.isActive[frame], isNext: frame > 0, isScaled: frame == 0)
            middle.pulses(&b, &pulses)
            middle.decode(pulses, isNext: frame > 0, &m)
        }
        if coded == 2, !isOnlyMiddle {
            // If the side was left out in the frame before, it begins anew.
            var pulses = InlineArray<320, Int32>(repeating: 0)
            let isNext = frame > 0 && !wasOnlyMiddle
            side.read(&b, isActive: side.isActive[frame], isNext: isNext, isScaled: frame == 0)
            side.pulses(&b, &pulses)
            side.decode(pulses, isNext: isNext, &s)
        }
        middle.frame += 1; side.frame += 1
        m[0] = lastMiddle.0; m[1] = lastMiddle.1
        lastMiddle = (m[n], m[n + 1])
        if coded == 2, outputs == 2 {
            s[0] = lastSide.0; s[1] = lastSide.1
            lastSide = (s[n], s[n + 1])
            unmix(&m, &s, now, n)
        }
        wasOnlyMiddle = isOnlyMiddle
        middle.up.run(m, n, &out, at)
        let made = n * 48 / rate
        if outputs == 2 {
            if coded == 2 { side.up.run(s, n, &out, at + far) } else if wasStereo { side.up.run(m, n, &out, at + far) } else { for i in 0..<made { out[at + far + i] = out[at + i] } }
        }
        return made
    }
    /// From the middle and the side to left and right. Part of the side is foretold by the middle.
    private mutating func unmix(_ m: inout InlineArray<322, Int16>, _ s: inout InlineArray<322, Int16>, _ now: (Int32, Int32), _ n: Int) {
        let soft = 8 * middle.rate, part = 65536 / Int32(soft)
        func step(_ to: Int32, _ from: Int32) -> Int32 { rounded(Int32(Int16(truncatingIfNeeded: to - from)) * part, 16) }
        let d = (step(now.0, weights.0), step(now.1, weights.1))
        var w = weights
        for i in 0..<n {
            if i < soft { w.0 += d.0; w.1 += d.1 } else { w = now }
            let sum = (Int32(m[i]) + Int32(m[i + 2]) + Int32(m[i + 1]) << 1) << 9
            var v = Int32(s[i + 1]) << 8 &+ scaled(sum, w.0)
            v = v &+ scaled(Int32(m[i + 1]) << 11, w.1)
            s[i + 1] = Int16(truncatingIfNeeded: short(rounded(v, 8)))
        }
        weights = now
        for i in 1...n {
            let a = Int32(m[i]), b = Int32(s[i])
            m[i] = Int16(truncatingIfNeeded: short(a + b)); s[i] = Int16(truncatingIfNeeded: short(a - b))
        }
    }
}
