// Sound/AAC.swift
// Advanced Audio Coding, the kind called LC that nearly all files have.

import MediaBits

/// How sound is coded, as files of films or the frames themselves say.
struct AACSettings: Sendable, Equatable {
    /// Which of 13 rates it is.
    var rateIndex: Int
    var rate: Int, channels: Int
    /// Which channels there are, or 0 if the sound itself says so.
    var layout: Int

    static let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

    /// From the few bytes that films have for it.
    init(_ d: RawSpan) throws(MediaError) {
        var b = Bits(d)
        func kind(_ b: inout Bits) -> Int { let k = b.take(5); return k == 31 ? 32 + b.take(6) : k }
        func frequency(_ b: inout Bits) -> (Int, Int) {
            let i = b.take(4)
            if i < 13 { return (i, Self.rates[i]) }
            let r = b.take(24)
            // The bands are those of the nearest rate.
            return (Self.rates.indices.min { abs(Self.rates[$0] - r) < abs(Self.rates[$1] - r) } ?? 4, r)
        }
        var k = kind(&b)
        (rateIndex, rate) = frequency(&b)
        layout = b.take(4)
        // What makes high frequencies out of low ones is left out: what remains is complete, but lower.
        if k == 5 || k == 29 { _ = frequency(&b); k = kind(&b) }
        guard k == 2 || k == 1, layout < 8, b.take(1) == 0, !b.isShort else { throw .unsupported }
        if b.flag() { b.skip(14) }
        b.skip(1)
        if layout == 0 { channels = Self.count(&b) } else { channels = layout == 7 ? 8 : layout }
        if channels == 0 || channels > 8 { throw .unsupported }
    }
    /// From the beginning of a frame that has it. Also tells where its sound begins and how long the frame is.
    init?(frame d: RawSpan, at i: Int, _ start: inout Int, _ length: inout Int) {
        guard i + 7 <= d.byteCount else { return nil }
        var b = Bits(d, at: i * 8)
        guard b.take(12) == 0xFFF else { return nil }
        b.skip(1)
        guard b.take(2) == 0 else { return nil }
        let hasCheck = !b.flag(), kind = b.take(2)
        rateIndex = b.take(4); b.skip(1); layout = b.take(3); b.skip(4)
        length = b.take(13); b.skip(11)
        guard kind < 2, rateIndex < 13, layout > 0, b.take(2) == 0, length >= 7 else { return nil }
        rate = Self.rates[rateIndex]; channels = layout == 7 ? 8 : layout
        start = hasCheck ? 9 : 7
    }
    /// How many channels an element says that there are.
    static func count(_ b: inout Bits) -> Int {
        b.skip(10)
        let front = b.take(4), side = b.take(4), back = b.take(4), low = b.take(2), data = b.take(3), coupled = b.take(4)
        for n in [4, 4, 3] where b.flag() { b.skip(n) }
        var n = low
        for _ in 0..<front + side + back { n += b.flag() ? 2 : 1; b.skip(4) }
        b.skip(low * 4 + data * 4 + coupled * 5)
        b.align()
        b.skip(b.take(8) * 8)
        return n
    }
}

struct AACDecoder: ~Copyable {
    private var long = CosineTransform<128>(size: 1024), short = CosineTransform<128>(size: 128)
    /// The numbers of two channels, and what each has left over from the last frame.
    private var lines = [Float](repeating: 0, count: 2 * 1024)
    private var overlaps: [[Float]], wasBent: [Bool]
    private var noise: UInt32 = 1
    /// The moments of each channel.
    private var made: [Float]
    let settings: AACSettings

    init(_ s: AACSettings) {
        settings = s
        made = [Float](repeating: 0, count: s.channels * 1024)
        overlaps = [[Float]](repeating: [Float](repeating: 0, count: 1024), count: s.channels); wasBent = [Bool](repeating: false, count: s.channels)
    }

    private static let scaleCodes = Codes(AACTables.scales.map { ($0 & 0xF_FFFF, Int($0 >> 20)) }, width: 9)
    /// What a code of a book stands for: four numbers, or two and two of nothing. Books without signs have one in the bits that follow for each number that isn't 0.
    private struct Meaning {
        var values = SIMD4<Float>.zero
        /// How far to shift the bits that follow, so that the sign of each number is the highest.
        var shifts = SIMD4<UInt32>.zero
        var signs: UInt8 = 0, isLong = false
    }
    /// All eleven books in one piece.
    private struct Books {
        var entries: [UInt32] = [], meanings: [Meaning] = []
        /// Where the entries and meanings of each begin.
        var starts = InlineArray<12, SIMD2<Int>>(repeating: .zero)
    }
    private static let books: Books = {
        var all = Books()
        for k in 0..<11 {
            let base = [3, 3, 3, 3, 9, 9, 8, 8, 13, 13, 17][k], n = k < 4 ? 4 : 2, less = [1, 1, 0, 0, 4, 4, 0, 0, 0, 0, 0][k]
            let count = n == 4 ? 81 : base * base, at = all.meanings.count
            all.starts[k + 1] = SIMD2(all.entries.count, at)
            all.entries += Codes(AACTables.numbers[at..<at + count].map { ($0 & 0xF_FFFF, Int($0 >> 20)) }, width: 9).entries
            for v in 0..<count {
                var m = Meaning(), v = v
                for i in (0..<n).reversed() {
                    let x = v % base - less
                    m.values[i] = Float(powerOf43(Double(abs(x)))) * (x < 0 ? -1 : 1)
                    if k == 10, x == 16 { m.isLong = true }
                    v /= base
                }
                if less == 0 { for i in 0..<n { m.shifts[i] = UInt32(m.signs); if m.values[i] != 0 { m.signs += 1 } } }
                all.meanings.append(m)
            }
        }
        return all
    }()
    /// How loud a level is.
    private static let scales: [Float] = (0..<256).map { Float(twoToThe(quarters: $0 - 160)) }
    private static let powers: [Float] = (0..<8192).map { Float(powerOf43(Double($0))) }
    /// Rising halves of windows: a sine, and one that Kaiser and Bessel are to thank for, for long and short blocks.
    private static let windows: [[Float]] = {
        func bessel(_ x: Double) -> Double { var s = 1.0, t = 1.0, k = 1.0; while t > 1e-13 * s { t *= (x / 2 / k) * (x / 2 / k); s += t; k += 1 }; return s }
        func bent(_ n: Int, _ alpha: Double) -> [Float] {
            let w = (0...n).map { i -> Double in let r = 2 * Double(i) / Double(n) - 1; return bessel(.pi * alpha * (1 - r * r).squareRoot()) }, all = w.reduce(0, +)
            var s = 0.0
            return (0..<n).map { s += w[$0]; return Float((s / all).squareRoot()) }
        }
        func sine(_ n: Int) -> [Float] { (0..<n).map { Float(sineAndCosine(.pi / Double(4 * n) * Double(2 * $0 + 1)).sine) } }
        return [sine(1024), bent(1024, 4), sine(128), bent(128, 6)]
    }()

    /// What a channel says before its numbers.
    private struct Shape {
        /// 0 for a long block, 1 before short ones, 2 for eight short ones, 3 after them.
        var kind = 0, isBent = false, bands = 0
        /// Short blocks that are alike have their loudness in common.
        var groups = InlineArray<8, Int>(repeating: 0), groupCount = 1
        var windows: Int { kind == 2 ? 8 : 1 }
    }
    private struct Channel {
        var shape = Shape(), books = InlineArray<128, UInt8>(repeating: 0), levels = InlineArray<128, Int16>(repeating: 0)
        /// Filters that shape noise in time: for each window up to three, as length, order, direction and coefficients.
        var filters: [(window: Int, length: Int, isDown: Bool, turns: [Float])] = []
    }

    /// Decodes a frame of 1024 samples a channel. Its number makes noise that is the same each time.
    mutating func decode(_ d: RawSpan, number: Int, into out: inout MutableSpan<Float>, at start: Int) -> Bool {
        var b = Bits(d), next = 0
        noise = UInt32(truncatingIfNeeded: number &+ 1) &* 0x9E37_79B1
        let channels = settings.channels
        // The order in which players want channels.
        let order: InlineArray<8, Int> = switch settings.layout { case 3: [2, 0, 1, 3, 4, 5, 6, 7]; case 4: [2, 0, 1, 3, 4, 5, 6, 7]; case 5: [2, 0, 1, 3, 4, 5, 6, 7]; case 6: [2, 0, 1, 4, 5, 3, 6, 7]; case 7: [2, 6, 7, 0, 1, 4, 5, 3]; default: [0, 1, 2, 3, 4, 5, 6, 7] }
        while true {
            let element = b.take(3)
            if b.isShort { return false }
            switch element {
            case 0, 3, 1:
                b.skip(4)
                let n = element == 1 ? 2 : 1
                guard next + n <= channels, read(&b, n) else { return false }
                for c in 0..<n { finish(c, next + c, order[next + c]) }
                next += n
            case 4:
                b.skip(4)
                let isAligned = b.flag()
                var n = b.take(8)
                if n == 255 { n += b.take(8) }
                if isAligned { b.align() }
                b.skip(n * 8)
            case 5: _ = AACSettings.count(&b)
            case 6:
                var n = b.take(4)
                if n == 15 { n += b.take(8) - 1 }
                b.skip(n * 8)
            case 7:
                if next == channels { interleave(&out, start) }
                return next == channels
            default: return false
            }
        }
    }
    private var shapes = InlineArray<2, Shape>(repeating: Shape())

    private mutating func read(_ b: inout Bits, _ n: Int) -> Bool {
        var all = InlineArray<2, Channel>(repeating: Channel()), pairs = InlineArray<128, Bool>(repeating: false)
        var isShared = false
        if n == 2 {
            isShared = b.flag()
            if isShared {
                guard let s = shape(&b) else { return false }
                all[0].shape = s; all[1].shape = s
                let kind = b.take(2)
                if kind == 3 { return false }
                for g in 0..<s.groupCount { for k in 0..<s.bands { pairs[g * 16 + k + (s.kind == 2 ? 0 : g)] = kind == 2 || kind == 1 && b.flag() } }
            }
        }
        for c in 0..<n { if !read(&b, &all[c], c, isShared) { return false } }
        if n == 2, isShared { join(&all, pairs, Self.widths(all[0].shape, settings.rateIndex)) }
        for c in 0..<n { shapes[c] = all[c].shape; if !all[c].filters.isEmpty { filter(&all[c], c, Self.widths(all[c].shape, settings.rateIndex)) } }
        return true
    }
    private static func widths(_ s: Shape, _ rate: Int) -> [UInt8] { s.kind == 2 ? AACTables.short[AACTables.rates[rate]] : AACTables.long[AACTables.rates[rate]] }

    private mutating func shape(_ b: inout Bits) -> Shape? {
        var s = Shape()
        b.skip(1)
        s.kind = b.take(2); s.isBent = b.flag()
        if s.kind == 2 {
            s.bands = b.take(4)
            s.groups[0] = 1
            for _ in 0..<7 { if b.flag() { s.groups[s.groupCount - 1] += 1 } else { s.groupCount += 1; s.groups[s.groupCount - 1] = 1 } }
        } else {
            s.bands = b.take(6); s.groups[0] = 1
            // Prediction from earlier frames is for another kind.
            if b.flag() { return nil }
        }
        return s.bands <= Self.widths(s, settings.rateIndex).count ? s : nil
    }

    private mutating func read(_ b: inout Bits, _ c: inout Channel, _ index: Int, _ isShared: Bool) -> Bool {
        let gain = b.take(8)
        if !isShared { guard let s = shape(&b) else { return false }; c.shape = s }
        let s = c.shape, isShort = s.kind == 2, widths = Self.widths(s, settings.rateIndex)
        // Which book each band has.
        for g in 0..<s.groupCount {
            var k = 0
            while k < s.bands {
                let book = b.take(4), w = isShort ? 3 : 5
                var n = 0, more = 0
                repeat { more = b.take(w); n += more } while more == 1 << w - 1
                if book == 12 || k + n > s.bands || n == 0 && b.isShort { return false }
                for _ in 0..<n { c.books[g * 16 + k] = UInt8(book); k += 1 }
            }
        }
        // How loud each is, or where it is, or how loud its noise.
        var level = gain, place = 0, hiss = gain - 90, isFirst = true
        for g in 0..<s.groupCount {
            for k in 0..<s.bands {
                let i = g * 16 + k
                switch c.books[i] {
                case 0: break
                case 13:
                    if isFirst { hiss += b.take(9) - 256; isFirst = false } else { hiss += Self.scaleCodes.next(&b) - 60 }
                    c.levels[i] = Int16(truncatingIfNeeded: hiss)
                case 14, 15: place += Self.scaleCodes.next(&b) - 60; c.levels[i] = Int16(truncatingIfNeeded: place)
                default: level += Self.scaleCodes.next(&b) - 60; c.levels[i] = Int16(truncatingIfNeeded: level); if level < 0 || level > 255 { return false }
                }
            }
        }
        var pulses: [(place: Int, size: Int)] = []
        if b.flag() {
            if isShort { return false }
            let n = b.take(2), first = b.take(6)
            var p = widths.prefix(first).reduce(0) { $0 + Int($1) }
            for _ in 0...n { p += b.take(5); pulses.append((p, b.take(4))) }
        }
        if b.flag() {
            for w in 0..<s.windows {
                let n = b.take(isShort ? 1 : 2)
                if n == 0 { continue }
                let fine = b.take(1) + 3
                for _ in 0..<n {
                    let length = b.take(isShort ? 4 : 6), order = b.take(isShort ? 3 : 5)
                    if order == 0 { c.filters.append((w, length, false, [])); continue }
                    if order > 20 { return false }
                    let isDown = b.flag(), size = fine - b.take(1)
                    let up = (Double(1 << (fine - 1)) - 0.5) / (.pi / 2), down = (Double(1 << (fine - 1)) + 0.5) / (.pi / 2)
                    c.filters.append((w, length, isDown, (0..<order).map { _ in let v = b.signed(size); return Float(sineAndCosine(Double(v) / (v >= 0 ? up : down)).sine) }))
                }
            }
        }
        if b.flag() { return false }
        return Self.numbers(&b, &c, widths, &lines, index * 1024, &noise, pulses)
    }

    private static func numbers(
        _ b: inout Bits, _ c: inout Channel, _ widths: [UInt8], _ lines: inout [Float], _ base: Int, _ noise: inout UInt32, _ pulses: [(place: Int, size: Int)]
    ) -> Bool {
        let s = c.shape, books = books, entries = books.entries.span, meanings = books.meanings.span, powers = powers.span, scales = scales.span, widths = widths.span
        var x = lines.mutableSpan
        for i in base..<base + 1024 { x[i] = 0 }
        var window = 0
        for g in 0..<s.groupCount {
            var from = 0
            for k in 0..<s.bands {
                let width = Int(widths[k]), book = Int(c.books[g * 16 + k])
                defer { from += width }
                if book == 0 || book > 13 { continue }
                let level = Int(c.levels[g * 16 + k]), first = books.starts[min(book, 11)]
                for w in window..<window + s.groups[g] {
                    let at = base + w * 128 + from
                    if book == 13 {
                        var sum: Float = 0
                        for i in at..<at + width { noise = noise &* 1_664_525 &+ 1_013_904_223; let v = Float(Int32(bitPattern: noise)); x[i] = v; sum += v * v }
                        let scale = Float(twoToThe(quarters: level)) / 32768 / sum.squareRoot()
                        for i in at..<at + width { x[i] *= scale }
                        continue
                    }
                    if !band(&b, entries.extracting(first.x...), meanings.extracting(first.y...), powers, scales[level & 255], book, &x, at, width) { return false }
                }
            }
            window += s.groups[g]
        }
        // Single numbers that would have needed a larger book.
        for p in pulses where p.place < 1024 {
            var k = 0, end = 0
            while k < widths.count { end += Int(widths[k]); if p.place < end { break }; k += 1 }
            if k >= s.bands || c.books[k] == 0 || c.books[k] > 12 { continue }
            let scale = Float(twoToThe(quarters: Int(c.levels[k]) - 160)), v = x[base + p.place]
            var n = 0
            while n < 8190, powers[n] * scale < v.magnitude * 0.99999 { n += 1 }
            x[base + p.place] = powers[min(n + p.size, 8191)] * (v > 0 ? scale : -scale)
        }
        return !b.isShort
    }

    /// Reads the numbers of a band: two or four for each code.
    @inline(never) private static func band(
        _ b: inout Bits, _ entries: Span<UInt32>, _ meanings: Span<Meaning>, _ powers: borrowing Span<Float>, _ scale: Float, _ book: Int,
        _ x: inout MutableSpan<Float>, _ at: Int, _ width: Int
    ) -> Bool {
        var x = x.mutableBytes, i = at &* 4
        let end = i &+ width &* 4
        // A loop for each kind of book, in which nothing has to be asked.
        switch book {
        case 1, 2: while i < end { if !fours(&b, entries, meanings, scale, false, &x, &i, end) { return false } }
        case 3, 4: while i < end { if !fours(&b, entries, meanings, scale, true, &x, &i, end) { return false } }
        case 5, 6: while i < end { if !pairs(&b, entries, meanings, powers, scale, false, false, &x, &i) { return false } }
        case 7...10: while i < end { if !pairs(&b, entries, meanings, powers, scale, true, false, &x, &i) { return false } }
        default: while i < end { if !pairs(&b, entries, meanings, powers, scale, true, true, &x, &i) { return false } }
        }
        return true
    }
    /// What the next code means, or nothing if there is no such one.
    @inline(__always) private static func meaning(_ a: inout UInt64, _ used: inout Int, _ entries: Span<UInt32>, _ meanings: Span<Meaning>, _ signs: inout SIMD4<UInt32>, _ hasSigns: Bool) -> Meaning? {
        var e = entries[Int(truncatingIfNeeded: a &>> 55)]
        if e & 0x8000_0000 != 0 { e = entries[Int(e &>> 8 & 0x7F_FFFF) &+ Int(truncatingIfNeeded: (a &<< 9) &>> UInt64(64 &- Int(e & 255)))] }
        if e == 0 { return nil }
        a = a &<< UInt64(e & 255); used &+= Int(e & 255)
        let m = meanings[Int(e &>> 8)]
        if hasSigns {
            signs = SIMD4(repeating: UInt32(truncatingIfNeeded: a &>> 32)) &<< m.shifts & SIMD4(repeating: 0x8000_0000)
            a = a &<< UInt64(m.signs); used &+= Int(m.signs)
        }
        return m
    }
    @inline(__always) private static func fours(
        _ b: inout Bits, _ entries: Span<UInt32>, _ meanings: Span<Meaning>, _ scale: Float, _ hasSigns: Bool, _ x: inout MutableRawSpan, _ i: inout Int, _ end: Int
    ) -> Bool {
        var a = b.ahead, used = 0, signs = SIMD4<UInt32>.zero
        // Two codes with their signs are never longer than the bits that are ahead.
        guard let m = meaning(&a, &used, entries, meanings, &signs, hasSigns) else { return false }
        x.storeBytes(of: m.values.negated(where: signs) * scale, toByteOffset: i, as: SIMD4<Float>.self); i &+= 16
        if i < end {
            guard let m = meaning(&a, &used, entries, meanings, &signs, hasSigns) else { return false }
            x.storeBytes(of: m.values.negated(where: signs) * scale, toByteOffset: i, as: SIMD4<Float>.self); i &+= 16
        }
        b.skip(used)
        return true
    }
    @inline(__always) private static func pairs(
        _ b: inout Bits, _ entries: Span<UInt32>, _ meanings: Span<Meaning>, _ powers: borrowing Span<Float>, _ scale: Float, _ hasSigns: Bool, _ canBeLong: Bool,
        _ x: inout MutableRawSpan, _ i: inout Int
    ) -> Bool {
        var a = b.ahead, used = 0, signs = SIMD4<UInt32>.zero
        guard let m = meaning(&a, &used, entries, meanings, &signs, hasSigns) else { return false }
        var y = m.values
        if canBeLong, m.isLong { b.skip(used); y = long(&b, y, powers); a = b.ahead; used = 0 }
        let v = y.negated(where: signs)
        guard let m = meaning(&a, &used, entries, meanings, &signs, hasSigns) else { return false }
        y = m.values
        b.skip(used)
        if canBeLong, m.isLong { y = long(&b, y, powers) }
        x.storeBytes(of: SIMD4(lowHalf: v.lowHalf, highHalf: y.negated(where: signs).lowHalf) * scale, toByteOffset: i, as: SIMD4<Float>.self); i &+= 16
        return true
    }
    /// The largest numbers follow, after ones for how long they are.
    @inline(never) private static func long(_ b: inout Bits, _ v: SIMD4<Float>, _ powers: borrowing Span<Float>) -> SIMD4<Float> {
        var y = v
        for j in 0..<2 where y[j] > 40 {
            var a = b.ahead
            let n = min((~a).leadingZeroBitCount, 8)
            a = a &<< UInt64(n &+ 1)
            y[j] = powers[1 &<< (n &+ 4) | Int(truncatingIfNeeded: a &>> UInt64(60 &- n))]
            b.skip(2 &* n &+ 5)
        }
        return y
    }

    // MARK: - Two channels

    private mutating func join(_ all: inout InlineArray<2, Channel>, _ pairs: InlineArray<128, Bool>, _ widths: [UInt8]) {
        let s = all[0].shape
        var x = lines.mutableSpan, window = 0
        for g in 0..<s.groupCount {
            var from = 0
            for k in 0..<s.bands {
                let i = g * 16 + k, n = Int(widths[k]), book = all[1].books[i]
                for w in window..<window + s.groups[g] {
                    let at = w * 128 + from
                    if book > 13 {
                        // Both have the same sound, but not as loud.
                        let v = Float(twoToThe(quarters: -Int(all[1].levels[i]))) * (book == 14 ? -1 : 1) * (pairs[i] ? -1 : 1)
                        for j in at..<at &+ n { x[1024 &+ j] = x[j] * v }
                    } else if pairs[i], book != 13, all[0].books[i] != 13 {
                        for j in at..<at &+ n { let m = x[j], d = x[1024 &+ j]; x[j] = m + d; x[1024 &+ j] = m - d }
                    }
                }
                from += n
            }
            window += s.groups[g]
        }
    }

    private mutating func filter(_ c: inout Channel, _ index: Int, _ widths: [UInt8]) {
        let isShort = c.shape.kind == 2
        // No band above these is filtered.
        let most = isShort ? [9, 9, 10][min(settings.rateIndex, 2)] + (settings.rateIndex > 2 ? 4 : 0) : [31, 31, 34, 40, 42, 51, 46, 46, 42, 42, 42, 39, 39][settings.rateIndex]
        var starts = [0]
        for w in widths { starts.append(starts.last! + Int(w)) }
        let edge = min(most, c.shape.bands)
        var x = lines.mutableSpan, window = -1, top = 0
        for f in c.filters {
            if f.window != window { window = f.window; top = widths.count }
            let low = max(top - f.length, 0), from = starts[min(low, edge)], to = starts[min(top, edge)]
            top = low
            if f.turns.isEmpty || from >= to { continue }
            var a = [Float](repeating: 0, count: 21), t = a
            for (m, k) in f.turns.enumerated() {
                for i in 0..<m { t[i] = a[i] + k * a[m - 1 - i] }
                for i in 0..<m { a[i] = t[i] }
                a[m] = k
            }
            let base = index * 1024 + window * 128, order = f.turns.count, step = f.isDown ? -1 : 1
            var i = base + (f.isDown ? to - 1 : from)
            for n in 0..<to - from {
                var v = x[i]
                for k in 0..<min(order, n) { v -= a[k] * x[i &- step &* (k &+ 1)] }
                x[i] = v
                i &+= step
            }
        }
    }

    // MARK: - To moments

    private mutating func interleave(_ out: inout MutableSpan<Float>, _ start: Int) {
        let n = settings.channels, all = made.span.bytes
        var out = out.mutableBytes
        if n == 1 { for i in Swift.stride(from: 0, to: 4096, by: 32) { out.storeBytes(of: all.load(fromByteOffset: i, as: SIMD8<Float>.self), toByteOffset: start * 4 + i, as: SIMD8<Float>.self) }; return }
        if n == 2 {
            for i in Swift.stride(from: 0, to: 4096, by: 16) {
                let a = all.load(fromByteOffset: i, as: SIMD4<Float>.self), b = all.load(fromByteOffset: 4096 &+ i, as: SIMD4<Float>.self)
                out.storeBytes(of: SIMD8(a[0], b[0], a[1], b[1], a[2], b[2], a[3], b[3]), toByteOffset: start &* 4 &+ 2 &* i, as: SIMD8<Float>.self)
            }
            return
        }
        for c in 0..<n { for i in 0..<1024 { out.storeBytes(of: all.load(fromByteOffset: (c &* 1024 &+ i) &* 4, as: Float.self), toByteOffset: (start &+ i &* n &+ c) &* 4, as: Float.self) } }
    }
    private mutating func finish(_ c: Int, _ channel: Int, _ place: Int) {
        Self.finish(shapes[c], c * 1024, &lines, &long, &short, &wasBent[channel], &overlaps[channel], &made, place * 1024)
    }
    private static func finish(
        _ s: Shape, _ base: Int, _ lines: inout [Float], _ long: inout CosineTransform<128>, _ short: inout CosineTransform<128>, _ wasBent: inout Bool, _ rest: inout [Float],
        _ made: inout [Float], _ start: Int
    ) {
        var out = made.mutableSpan
        // The halves of windows: the first is that of the last frame.
        let was = wasBent ? 1 : 0, now = s.isBent ? 1 : 0
        wasBent = s.isBent
        var x = lines.mutableSpan
        if s.kind == 2 {
            let up = windows[2 + was], down = windows[2 + now]
            for w in 0..<8 { short.run(&x, at: base + w * 128) }
            eight(x.span, base, up.span, down.span, &rest, &out, start)
        } else {
            let up = windows[s.kind == 3 ? 2 + was : was], down = windows[s.kind == 1 ? 2 + now : now]
            long.run(&x, at: base)
            one(x.span, base, s.kind, up.span, down.span, &rest, &out, start)
        }
    }
    private static func one(
        _ y: borrowing Span<Float>, _ base: Int, _ kind: Int, _ up: borrowing Span<Float>, _ down: borrowing Span<Float>, _ rest: inout [Float],
        _ out: inout MutableSpan<Float>, _ start: Int
    ) {
        typealias F = SIMD8<Float>
        var all = rest.mutableSpan, old = all.mutableBytes, out = out.mutableBytes
        let y = y.bytes, up = up.bytes, down = down.bytes, zero = F.zero, one = F(repeating: 1)
        @inline(__always) func turned(_ s: borrowing RawSpan, _ i: Int) -> F { s.load(fromByteOffset: i &* 4, as: F.self).reversed }
        // The second half of a rising window, and the first of a falling one, are the first in reverse.
        for g in 0..<64 {
            let i = g &* 8, j = 1016 &- i
            let p = y.load(fromByteOffset: (base &+ 512 &+ i) &* 4, as: F.self) / 1024, q = turned(y, base &+ 504 &- i) / -1024
            let u = kind != 3 ? up.load(fromByteOffset: i &* 4, as: F.self) : i < 448 ? zero : up.load(fromByteOffset: (i &- 448) &* 4, as: F.self)
            let v = kind != 3 ? turned(up, j) : i < 448 ? one : turned(up, 568 &- i)
            let a = old.bytes.load(fromByteOffset: i &* 4, as: F.self) + p * u, b = turned(old.bytes, j) - p * v
            out.storeBytes(of: a, toByteOffset: (start &+ i) &* 4, as: F.self)
            out.storeBytes(of: b.reversed, toByteOffset: (start &+ j) &* 4, as: F.self)
            let w = kind != 1 ? turned(down, j) : i < 448 ? one : turned(down, 568 &- i)
            let z = kind != 1 ? down.load(fromByteOffset: i &* 4, as: F.self) : i < 448 ? zero : down.load(fromByteOffset: (i &- 448) &* 4, as: F.self)
            old.storeBytes(of: q * w, toByteOffset: i &* 4, as: F.self)
            old.storeBytes(of: (q * z).reversed, toByteOffset: j &* 4, as: F.self)
        }
    }
    private static func eight(
        _ y: borrowing Span<Float>, _ base: Int, _ up: borrowing Span<Float>, _ down: borrowing Span<Float>, _ rest: inout [Float],
        _ out: inout MutableSpan<Float>, _ start: Int
    ) {
        var old = rest.mutableSpan, all = InlineArray<2048, Float>(repeating: 0)
        let k: Float = 2.0 / 256
        for w in 0..<8 {
            let at = 448 + w * 128, b = base + w * 128
            for i in 0..<128 {
                let v = i < 64 ? y[b &+ 64 &+ i] : -y[b &+ 191 &- i], u = i < 64 ? -y[b &+ 63 &- i] : -y[b &+ i &- 64]
                all[at &+ i] += v * k * (w == 0 ? up[i] : down[i])
                all[at &+ 128 &+ i] += u * k * down[127 &- i]
            }
        }
        for i in 0..<1024 { out[start &+ i] = old[i] + all[i]; old[i] = all[1024 &+ i] }
    }
}
