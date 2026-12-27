// Sound/MP3.swift
// MPEG audio, all three layers of all versions. Files of the third are called MP3.

import MediaBits

/// What a frame says about itself.
struct MPEGHeader: BitwiseCopyable, Equatable {
    /// 1, 2, or 3 for 2.5. The layer is 1, 2 or 3.
    var version = 1, layer = 3
    var bitRate = 0, rateIndex = 0, isPadded = false, hasCheck = false
    /// 0 for two channels, 1 for joint, 2 for two languages, 3 for a single one.
    var mode = 0, joint = 0

    init?(_ d: borrowing RawSpan, at i: Int) {
        guard i >= 0, i &+ 4 <= d.byteCount else { return nil }
        let h = d.load(fromByteOffset: i, as: UInt32.self, .bigEndian)
        guard h &>> 21 == 0x7FF, h &>> 19 & 3 != 1, h &>> 17 & 3 != 0, h &>> 12 & 15 != 15, h &>> 10 & 3 != 3 else { return nil }
        version = switch h &>> 19 & 3 { case 3: 1; case 2: 2; default: 3 }
        layer = 4 - Int(h &>> 17 & 3)
        hasCheck = h &>> 16 & 1 == 0
        rateIndex = Int(h &>> 10 & 3)
        isPadded = h &>> 9 & 1 == 1
        mode = Int(h &>> 6 & 3); joint = Int(h &>> 4 & 3)
        let k = Int(h &>> 12 & 15)
        let all: InlineArray<5, InlineArray<15, Int>> = [
            [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448], [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
            [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320], [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
            [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
        ]
        bitRate = all[version == 1 ? layer - 1 : layer == 1 ? 3 : 4][k] * 1000
    }
    var channels: Int { mode == 3 ? 1 : 2 }
    var rate: Int { (rateIndex == 0 ? 44100 : rateIndex == 1 ? 48000 : 32000) >> (version - 1) }
    /// How many samples it has for each channel.
    var samples: Int { layer == 1 ? 384 : layer == 3 && version > 1 ? 576 : 1152 }
    /// How long it is, or `nil` if it doesn't say so.
    var length: Int? {
        if bitRate == 0 { return nil }
        return layer == 1 ? (12 * bitRate / rate + (isPadded ? 1 : 0)) * 4 : samples / 8 * bitRate / rate + (isPadded ? 1 : 0)
    }
    /// Whether another one can be from the same stream.
    func fits(_ o: MPEGHeader) -> Bool { version == o.version && layer == o.layer && rateIndex == o.rateIndex && (bitRate == 0) == (o.bitRate == 0) }
    /// Of the nine rates, the slowest three first.
    var place: Int { rateIndex + (3 - version) * 3 }
}

/// Where the frames of a stream are, and what of them is meant to be heard.
struct MPEGFrames: Sendable {
    var starts: [Int] = [], ends: [Int] = [], header: MPEGHeader
    /// How many samples come before what was recorded, and how many there are of that if it is known.
    var skip = 0, length: Int?

    init(_ d: borrowing RawSpan) throws(MediaError) {
        var i = 0
        // Titles and pictures at the beginning.
        while i &+ 10 <= d.byteCount, d.load(fromByteOffset: i, as: UInt8.self) == 0x49, d.load(fromByteOffset: i &+ 1, as: UInt8.self) == 0x44, d.load(fromByteOffset: i &+ 2, as: UInt8.self) == 0x33 {
            let n = d.load(fromByteOffset: i &+ 6, as: UInt32.self, .bigEndian)
            i &+= 10 &+ Int(n & 0x7F | n &>> 1 & 0x3F80 | n &>> 2 & 0x1F_C000 | n &>> 3 & 0xFE0_0000)
        }
        // The first one is where three follow each other.
        var free: Int?
        func length(_ h: MPEGHeader, _ free: Int?) -> Int? { h.length ?? free.map { $0 + (h.isPadded ? h.layer == 1 ? 4 : 1 : 0) } }
        func isStart(_ i: Int, _ free: Int?) -> Bool {
            guard let h = MPEGHeader(d, at: i) else { return false }
            var k = i
            for _ in 0..<3 {
                guard let g = MPEGHeader(d, at: k), h.fits(g), let n = length(g, free) else { return k > i && (k &+ 128 >= d.byteCount || d.load(fromByteOffset: k, as: UInt8.self) == 0) }
                k &+= n
                if k == d.byteCount { return true }
            }
            return true
        }
        func measure(_ i: Int) -> Int? {
            guard let h = MPEGHeader(d, at: i), h.bitRate == 0 else { return nil }
            var k = i &+ 24
            while k < i &+ 2304 {
                if let g = MPEGHeader(d, at: k), h.fits(g) { let n = k &- i &- (h.isPadded ? h.layer == 1 ? 4 : 1 : 0); if isStart(i, n) { return n } }
                k &+= 1
            }
            return nil
        }
        var first: MPEGHeader?
        while i &+ 4 <= d.byteCount {
            if d.load(fromByteOffset: i, as: UInt8.self) == 0xFF, let h = MPEGHeader(d, at: i) {
                free = measure(i)
                if isStart(i, free) { first = h; break }
            }
            i &+= 1
        }
        guard let first else { throw .unsupported }
        header = first
        while i &+ 4 <= d.byteCount {
            guard let h = MPEGHeader(d, at: i), first.fits(h), let n = length(h, free) else {
                // Something else is in between, or it is the end.
                i &+= 1
                while i &+ 4 <= d.byteCount, !(d.load(fromByteOffset: i, as: UInt8.self) == 0xFF && MPEGHeader(d, at: i).map { first.fits($0) } == true && isStart(i, free)) { i &+= 1 }
                continue
            }
            if i &+ n > d.byteCount { break }
            starts.append(i); ends.append(i &+ n)
            i &+= n
        }
        readNote(d)
    }
    /// The first frame of most files has no sound, but says how much of the rest there is.
    private mutating func readNote(_ d: borrowing RawSpan) {
        guard header.layer == 3, let start = starts.first, let end = ends.first else { return }
        let side = header.version == 1 ? header.channels == 1 ? 17 : 32 : header.channels == 1 ? 9 : 17
        var i = start &+ 4 &+ side
        guard i &+ 8 <= end else { return }
        let name = d.load(fromByteOffset: i, as: UInt32.self, .bigEndian)
        if name == 0x5662_7269 || start &+ 40 <= end && d.load(fromByteOffset: start &+ 36, as: UInt32.self, .bigEndian) == 0x5662_7269 { starts.removeFirst(); ends.removeFirst(); return }
        guard name == 0x5869_6E67 || name == 0x496E_666F else { return }
        let flags = d.load(fromByteOffset: i &+ 4, as: UInt32.self, .bigEndian)
        i &+= 8 &+ (flags & 1 != 0 ? 4 : 0) &+ (flags & 2 != 0 ? 4 : 0) &+ (flags & 4 != 0 ? 100 : 0) &+ (flags & 8 != 0 ? 4 : 0)
        starts.removeFirst(); ends.removeFirst()
        guard i &+ 24 <= end, d.load(fromByteOffset: i, as: UInt8.self) != 0 else { return }
        let gap = d.load(fromByteOffset: i &+ 20, as: UInt32.self, .bigEndian), before = Int(gap &>> 12 & 0xFFF), after = Int(gap & 0xFFF)
        // The decoder itself is 529 samples late.
        skip = before &+ 529
        length = max(starts.count * header.samples - before - after, 0)
    }
}

/// Decodes one frame after the other. Each needs what was left over of those before.
struct MP3Decoder: ~Copyable {
    /// Bytes that later frames may still want.
    private var stock: [UInt8] = []
    /// The numbers of a granule for both channels, and those of its subbands: 32 rows for each channel, one after the other in time.
    private var lines = [Float](repeating: 0, count: 2 * 576 + 32), spare = [Float](repeating: 0, count: 576)
    private var overlap = [Float](repeating: 0, count: 2 * 9 * 32)
    private var synthesis = [Synthesis(), Synthesis()]
    private var loudness = InlineArray<2, InlineArray<40, UInt8>>(repeating: .init(repeating: 0))
    private static let powers: [Float] = (0..<8207).map { Float(powerOf43(Double($0))) }
    /// How to split two channels up again.
    private static let shares: [SIMD2<Float>] = (0..<7).map { let w = sineAndCosine(.pi / 12 * Double($0)); return SIMD2(Float(w.sine / (w.sine + w.cosine)), Float(w.cosine / (w.sine + w.cosine))) }

    private struct Granule {
        var length = 0, pairs = 0, gain = 0, squeezed = 0, kind = 0, isMixed = false, tables = SIMD3<Int>(0, 0, 0), regions = SIMD2<Int>(0, 0)
        var quieter = SIMD3<Int>(0, 0, 0), isRaised = false, isCoarse = false, second = 0, repeats = 0
        /// How wide its bands are. The first ones are of long blocks, the others three each of short ones.
        var widths = InlineArray<40, UInt8>(repeating: 0), longs = 22, count = 22
        /// How many numbers aren't 0.
        var used = 0
    }

    /// - Parameter out: Gets the samples, those of all channels next to each other.
    /// - Returns: False if a frame is damaged, or needs one that is missing. It is silent then.
    mutating func decode(_ frame: borrowing RawSpan, _ h: MPEGHeader, into out: inout MutableSpan<Float>, at start: Int) -> Bool {
        let from = 4 + (h.hasCheck ? 2 : 0)
        guard frame.byteCount > from else { return false }
        var bits = Bits(frame.extracting(from..<frame.byteCount))
        if h.layer < 3 { return simple(&bits, h, &out, start) }
        var granules = InlineArray<4, Granule>(repeating: Granule())
        let channels = h.channels, count = h.version == 1 ? 2 : 1
        guard let back = Self.readSide(&bits, h, &granules) else { self.stock.removeAll(keepingCapacity: true); return false }
        var stock: [UInt8] = []
        swap(&stock, &self.stock)
        defer { swap(&stock, &self.stock) }
        let old = stock.count, isThere = back <= old, body = from + bits.position / 8
        // What this frame needs of those before, then its own.
        if old > back { stock.removeFirst(old - back) }
        stock.reserveCapacity(4096)
        for i in body..<max(frame.byteCount, body) { stock.append(frame.load(fromByteOffset: i, as: UInt8.self)) }
        defer { if stock.count > 511 { stock.removeFirst(stock.count - 511) } }
        guard isThere else { return false }
        var place = 0
        for g in 0..<count {
            for c in 0..<channels {
                let k = g * channels + c
                let b = Bits(stock.span.bytes, at: place)
                read(b, &granules[k], h, c)
                place += granules[k].length
            }
            if channels == 2 { Self.join(&lines, &loudness[1], granules[g * 2], granules[g * 2 + 1], h) }
            for c in 0..<channels {
                Self.transform(granules[g * channels + c], c, h, &lines, &spare, &overlap, &synthesis[c].rows)
                synthesis[c].run(18, &out, start + (g * 576) * channels + c, channels)
            }
        }
        let past = min(place / 8 + (place & 7 != 0 ? 1 : 0), stock.count)
        stock.removeFirst(past)
        return true
    }

    // MARK: - Reading

    private static func readSide(_ b: inout Bits, _ h: MPEGHeader, _ all: inout InlineArray<4, Granule>) -> Int? {
        let channels = h.channels, isFirst = h.version == 1
        let back: Int
        var repeats = 0
        if isFirst { back = b.take(9); b.skip(channels == 1 ? 5 : 3); repeats = b.take(4 * channels) } else { back = b.take(8); b.skip(channels) }
        let wide = max(h.place - 1, 0)
        let allLong = MP3Tables.long, allShort = MP3Tables.short, long = allLong.span, short = allShort.span
        for k in 0..<(isFirst ? 2 : 1) * channels {
            var g = Granule()
            g.length = b.take(12); g.pairs = b.take(9); g.gain = b.take(8); g.squeezed = b.take(isFirst ? 4 : 9)
            if g.pairs > 288 { return nil }
            if b.flag() {
                g.kind = b.take(2); g.isMixed = b.flag()
                if g.kind == 0 { return nil }
                g.tables = SIMD3(b.take(5), b.take(5), 0)
                g.quieter = SIMD3(b.take(3), b.take(3), b.take(3))
                g.regions = SIMD2(g.kind == 2 && !g.isMixed ? 9 : 8, 40)
            } else {
                g.tables = SIMD3(b.take(5), b.take(5), b.take(5))
                g.regions.x = b.take(4) + 1; g.regions.y = g.regions.x + b.take(3) + 1
            }
            g.longs = g.kind != 2 ? 22 : g.isMixed ? isFirst ? 8 : 6 : 0
            for i in 0..<g.longs { g.widths[i] = long[wide * 22 + i] }
            g.count = g.longs
            if g.kind == 2 {
                for i in (g.isMixed ? 3 : 0)..<13 { for _ in 0..<3 { g.widths[g.count] = short[wide * 13 + i]; g.count += 1 } }
            }
            g.isRaised = isFirst ? b.flag() : g.squeezed >= 500
            g.isCoarse = b.flag(); g.second = b.take(1)
            // The second granule can have the loudness of the first.
            if isFirst, k >= channels, g.kind != 2 { g.repeats = repeats >> (4 * (channels - 1 - (k - channels))) & 15 }
            all[k] = g
        }
        return b.isShort ? nil : back
    }

    /// Reads how loud the bands are, and then all numbers of a channel.
    private mutating func read(_ bits: consuming Bits, _ g: inout Granule, _ h: MPEGHeader, _ c: Int) {
        let end = bits.position + g.length, isShort = g.kind == 2
        // Four groups of bands, and how many bits each has for a number.
        var sizes = SIMD4<Int>(repeating: 0), counts = SIMD4<Int>(repeating: 0)
        var isPlaced = false
        if h.version == 1 {
            let slow: InlineArray<16, UInt8> = [0x00, 0x01, 0x02, 0x03, 0x30, 0x11, 0x12, 0x13, 0x21, 0x22, 0x23, 0x31, 0x32, 0x33, 0x42, 0x43]
            let s = Int(slow[g.squeezed])
            sizes = SIMD4(s >> 4, s >> 4, s & 15, s & 15)
            counts = !isShort ? SIMD4(6, 5, 5, 5) : g.isMixed ? SIMD4(8, 9, 6, 12) : SIMD4(9, 9, 6, 12)
        } else {
            isPlaced = h.mode == 1 && h.joint & 1 == 1 && c == 1
            var s = isPlaced ? g.squeezed >> 1 : g.squeezed, k = isPlaced ? 3 : 0
            let bases: InlineArray<6, SIMD4<Int>> = [SIMD4(5, 5, 4, 4), SIMD4(5, 5, 4, 1), SIMD4(4, 3, 1, 1), SIMD4(5, 6, 6, 1), SIMD4(4, 4, 4, 1), SIMD4(4, 3, 1, 1)]
            let groups: InlineArray<18, SIMD4<Int>> = [
                SIMD4(6, 5, 5, 5), SIMD4(6, 5, 7, 3), SIMD4(11, 10, 0, 0), SIMD4(7, 7, 7, 0), SIMD4(6, 6, 6, 3), SIMD4(8, 8, 5, 0),
                SIMD4(6, 9, 9, 9), SIMD4(6, 9, 12, 6), SIMD4(15, 18, 0, 0), SIMD4(6, 15, 12, 0), SIMD4(6, 12, 9, 6), SIMD4(6, 18, 9, 0),
                SIMD4(9, 9, 9, 9), SIMD4(9, 9, 12, 6), SIMD4(18, 18, 0, 0), SIMD4(12, 12, 12, 0), SIMD4(12, 9, 9, 6), SIMD4(15, 12, 9, 0),
            ]
            while true {
                let n = bases[k], all = n.x * n.y * n.z * n.w
                if s < all { sizes = SIMD4(s / (n.y * n.z * n.w) % n.x, s / (n.z * n.w) % n.y, s / n.w % n.z, s % n.w); break }
                s -= all; k += 1
                if k == 3 || k == 6 { k -= 1; s = 0 }
            }
            counts = groups[(!isShort ? 0 : g.isMixed ? 6 : 12) + k]
        }
        var levels = InlineArray<40, Int>(repeating: 0), i = 0
        for part in 0..<4 {
            let isOld = g.repeats >> (3 - part) & 1 == 1, n = sizes[part]
            for _ in 0..<counts[part] {
                if !isOld {
                    let v = bits.take(n)
                    // The highest number means that it has no place.
                    loudness[c][i] = isPlaced && n > 0 && v == 1 << n - 1 ? 255 : UInt8(truncatingIfNeeded: v)
                    levels[i] = v
                } else { levels[i] = Int(loudness[c][i]) }
                i += 1
            }
        }
        while i < 40 { loudness[c][i] = 0; i += 1 }
        let step = g.isCoarse ? 4 : 2
        if isShort { for i in g.longs..<g.count { levels[i] += g.quieter[(i - g.longs) % 3] * (g.isCoarse ? 2 : 4) } }
        else if g.isRaised { let more: InlineArray<11, Int> = [1, 1, 1, 1, 2, 2, 3, 3, 3, 2, 0]; for i in 0..<11 { levels[11 + i] += more[i] } }
        // Middle and side are quieter by the root of two each.
        let gain = g.gain - 210 - (h.mode == 1 && h.joint & 2 != 0 ? 2 : 0)
        var scales = InlineArray<40, Float>(repeating: 0)
        for i in 0..<g.count { scales[i] = Float(twoToThe(quarters: gain - levels[i] * step)) }
        numbers(&bits, &g, scales, end, c * 576)
    }

    private mutating func numbers(_ bits: inout Bits, _ g: inout Granule, _ scales: InlineArray<40, Float>, _ end: Int, _ base: Int) {
        let tables = (Self.powers, MP3Tables.codes, MP3Tables.fours, MP3Tables.starts, MP3Tables.more)
        let powers = tables.0.span, codes = tables.1.span, fours = tables.2.span, starts = tables.3.span, more = tables.4.span
        var out = lines.mutableSpan
        var i = 0, band = -1, edge = 0, scale: Float = 0
        let big = g.pairs * 2
        while i < big, bits.position < end {
            band += 1
            if band == g.count { break }
            edge += Int(g.widths[band]); scale = scales[band]
            let t = g.tables[band < g.regions.x ? 0 : band < g.regions.y ? 1 : 2], first = Int(starts[t]), extra = UInt64(more[t]), last = min(edge, big)
            if t == 0 { while i < last { out[base + i] = 0; i += 1 }; continue }
            while i < last {
                var a = bits.ahead, w: UInt64 = 5, used = 0
                var leaf = Int(codes[first &+ Int(truncatingIfNeeded: a &>> 59)])
                while leaf < 0 {
                    a = a &<< w; used &+= Int(w); w = UInt64(leaf & 7)
                    leaf = Int(codes[first &+ Int(truncatingIfNeeded: a &>> (64 &- w)) &- leaf &>> 3])
                }
                a = a &<< UInt64(leaf &>> 8); used &+= leaf &>> 8
                for k in 0..<2 {
                    var v = leaf &>> (k &<< 2) & 15
                    if v == 15, extra > 0 { v &+= Int(truncatingIfNeeded: a &>> (64 &- extra)); a = a &<< extra; used &+= Int(extra) }
                    let sign = UInt32(truncatingIfNeeded: a &>> 63) &<< 31, isThere = v == 0 ? 0 : 1
                    out[base &+ i &+ k] = Float(bitPattern: (powers[v] * scale).bitPattern ^ sign)
                    a = a &<< UInt64(isThere); used &+= isThere
                }
                bits.skip(used)
                if bits.position > end { out[base + i] = 0; out[base + i + 1] = 0; break }
                i &+= 2
            }
        }
        // Then there are only numbers of up to 1, four at a time.
        i = min(i, big)
        let table = g.second * 28
        search: while bits.position < end {
            var a = bits.ahead
            var leaf = Int(fours[table &+ Int(truncatingIfNeeded: a &>> 60)])
            if leaf & 8 == 0 { leaf = Int(fours[table &+ leaf &>> 3 &+ Int(truncatingIfNeeded: (a &<< 4) &>> UInt64(64 &- leaf & 3))]) }
            a = a &<< UInt64(leaf & 7); bits.skip(leaf & 7)
            if bits.position > end { break }
            for k in 0..<4 {
                if i == edge {
                    band += 1
                    if band >= g.count { break search }
                    edge += Int(g.widths[band]); scale = scales[band]
                }
                if leaf & (128 &>> k) != 0 { out[base &+ i] = a &>> 63 == 1 ? -scale : scale; a = a &<< 1; bits.skip(1) } else { out[base &+ i] = 0 }
                i &+= 1
            }
        }
        g.used = i
        while i < 576 { out[base &+ i] = 0; i &+= 1 }
    }

    // MARK: - Two channels

    private static func join(_ lines: inout [Float], _ places: inout InlineArray<40, UInt8>, _ a: Granule, _ b: Granule, _ h: MPEGHeader) {
        guard h.mode == 1, h.joint != 0 else { return }
        let isMiddle = h.joint & 2 != 0
        var x = lines.mutableSpan
        func middle(_ x: inout MutableSpan<Float>, _ r: Range<Int>) { for i in r { let m = x[i], s = x[i &+ 576]; x[i] = m + s; x[i &+ 576] = m - s } }
        if h.joint & 1 == 0 { return middle(&x, 0..<max(a.used, b.used)) }
        // Above the last number of the right channel, both have the same sound with different loudness.
        var top = SIMD3<Int>(repeating: -1), i = 576
        for k in 0..<b.count {
            for _ in 0..<b.widths[k] { if x[i] != 0 { top[k % 3] = k }; i += 1 }
        }
        if b.longs > 0 { top = SIMD3(repeating: top.max()) }
        let blocks = b.kind == 2 ? 3 : 1, none: UInt8 = h.version == 1 ? 3 : 0
        for k in 0..<blocks { let i = b.count - blocks + k; places[i] = top[k] >= i - blocks ? none : places[i - blocks] }
        i = 0
        let s: Float = isMiddle ? 1.4142135 : 1
        for k in 0..<b.count {
            let n = Int(b.widths[k]), place = Int(places[k])
            if k > top[k % 3], place < (h.version == 1 ? 7 : 64) {
                var w = SIMD2<Float>(1, 1)
                if h.version == 1 { w = shares[place] }
                else { let v = Float(twoToThe(quarters: -(((place + 1) >> 1) << (b.squeezed & 1)))); if place & 1 == 1 { w.x = v } else { w.y = v } }
                w *= s
                for j in i..<i + n { x[j &+ 576] = x[j] * w.y; x[j] *= w.x }
            } else if isMiddle { middle(&x, i..<i + n) }
            i += n
        }
    }

    // MARK: - From lines to subbands

    private static func transform(
        _ g: Granule, _ c: Int, _ h: MPEGHeader, _ lines: inout [Float], _ spare: inout [Float], _ overlap: inout [Float], _ rows: inout [Float]
    ) {
        let base = c * 576, longs = g.kind != 2 ? 32 : g.isMixed ? h.place == 2 ? 4 : 2 : 0
        var x = lines.mutableSpan
        if g.kind == 2 {
            // The numbers of three short blocks lie one after the other in each band.
            var i = base + longs * 18, k = g.longs
            while k < g.count {
                let n = Int(g.widths[k])
                for j in 0..<n { for w in 0..<3 { spare[j * 3 + w] = x[i + w * n + j] } }
                for j in 0..<n * 3 { x[i + j] = spare[j] }
                i += n * 3; k += 3
            }
        }
        // Neighbours have spilled into each other.
        let cs: SIMD8<Float> = [0.85749293, 0.88174200, 0.94962865, 0.98331459, 0.99551782, 0.99916056, 0.99989920, 0.99999316]
        let ca: SIMD8<Float> = [0.51449576, 0.47173197, 0.31337745, 0.18191320, 0.09457419, 0.04096558, 0.01419856, 0.00369997]
        for b in 1..<max(longs, 1) {
            let at = base + b * 18
            for i in 0..<8 { let u = x[at &+ i], d = x[at &- 1 &- i]; x[at &+ i] = u * cs[i] - d * ca[i]; x[at &- 1 &- i] = u * ca[i] + d * cs[i] }
        }
        var old = overlap.mutableSpan, new = rows.mutableSpan
        for b in stride(from: 0, to: 32, by: 4) {
            if longs > b { long(x.span, base, b, g.kind == 3 && !(g.isMixed && b == 0), &old, c, &new, min(longs - b, 4)) }
            if longs < b + 4 { short(x.span, base, b, &old, c, &new, max(longs - b, 0)) }
        }
    }

    /// Four numbers of neighbouring subbands.
    @inline(__always) private static func four(_ x: borrowing Span<Float>, _ i: Int) -> SIMD4<Float> { SIMD4(x[i], x[i &+ 18], x[i &+ 36], x[i &+ 54]) }
    @inline(__always) private static func put(_ v: SIMD4<Float>, _ rows: inout MutableSpan<Float>, _ b: Int, _ t: Int, _ from: Int, _ to: Int) {
        // Every other number of every other subband has the wrong sign.
        let s = t & 1 == 0 ? v : v * SIMD4(1, -1, 1, -1)
        let i = b &* Synthesis.width &+ Synthesis.past &+ t
        if to &- from == 4 { rows[i] = s[0]; rows[i &+ Synthesis.width] = s[1]; rows[i &+ 2 &* Synthesis.width] = s[2]; rows[i &+ 3 &* Synthesis.width] = s[3]; return }
        for l in from..<to { rows[(b &+ l) &* Synthesis.width &+ Synthesis.past &+ t] = s[l] }
    }
    @inline(__always) private static func dct9(_ y: inout InlineArray<9, SIMD4<Float>>) {
        var s0 = y[0], s2 = y[2], s4 = y[4], s6 = y[6], s8 = y[8]
        var t0 = s0 + s6 * 0.5
        s0 -= s6
        var t4 = (s4 + s2) * 0.93969262, t2 = (s8 + s2) * 0.76604444
        s6 = (s4 - s8) * 0.17364818
        s4 += s8 - s2
        s2 = s0 - s4 * 0.5
        y[4] = s4 + s0
        s8 = t0 - t2 + s6
        s0 = t0 - t4 + t2
        s4 = t0 + t4 - s6
        var s1 = y[1], s3 = y[3], s5 = y[5], s7 = y[7]
        s3 *= 0.86602540
        t0 = (s5 + s1) * 0.98480775
        t4 = (s5 - s7) * 0.34202014
        t2 = (s1 + s7) * 0.64278761
        s1 = (s1 - s5 - s7) * 0.86602540
        s5 = t0 - s3 - t2
        s7 = t4 - s3 - t0
        s3 = t4 + s3 - t2
        y[0] = s4 - s7; y[1] = s2 + s1; y[2] = s0 - s3; y[3] = s8 + s5
        y[5] = s8 - s5; y[6] = s0 + s3; y[7] = s2 - s1; y[8] = s4 + s7
    }
    private static let turns: [Float] = (0..<18).map { i in let w = sineAndCosine(.pi / 72 * Double(2 * (i % 9) + 19)); return Float(i < 9 ? w.sine : w.cosine) }
    /// The sine for 9 numbers and the cosine, for long blocks, and for those after a short one.
    private static let windows: [Float] = {
        var all = (0..<18).map { i -> Float in let w = sineAndCosine(.pi / 72 * Double(35 - 2 * (i % 9))); return Float(i < 9 ? w.sine : w.cosine) }
        for i in 0..<18 {
            let k = i % 9, w = sineAndCosine(.pi / 24 * Double(11 - 2 * max(k - 6, 0)))
            all.append(k < 6 ? i < 9 ? 1 : 0 : Float(i < 9 ? w.sine : w.cosine))
        }
        return all
    }()

    private static func long(_ x: borrowing Span<Float>, _ base: Int, _ b: Int, _ isAfterShort: Bool, _ overlap: inout MutableSpan<Float>, _ c: Int, _ rows: inout MutableSpan<Float>, _ lanes: Int) {
        var co = InlineArray<9, SIMD4<Float>>(repeating: .zero), si = co
        let at = base + b * 18
        co[0] = -four(x, at); si[0] = four(x, at + 17)
        for i in 0..<4 {
            let a = four(x, at + 4 * i + 1), b = four(x, at + 4 * i + 2), c = four(x, at + 4 * i + 3), d = four(x, at + 4 * i + 4)
            si[8 - 2 * i] = a - b; co[1 + 2 * i] = a + b
            si[7 - 2 * i] = d - c; co[2 + 2 * i] = -(c + d)
        }
        dct9(&co); dct9(&si)
        si[1] = -si[1]; si[3] = -si[3]; si[5] = -si[5]; si[7] = -si[7]
        let turns = Self.turns.span, windows = Self.windows.span, w = isAfterShort ? 18 : 0, o = (c * 9 * 32) + b
        for i in 0..<9 {
            var old = SIMD4<Float>.zero
            for l in 0..<lanes { old[l] = overlap[o &+ i &* 32 &+ l] }
            let sum = co[i] * turns[9 + i] + si[i] * turns[i], next = co[i] * turns[i] - si[i] * turns[9 + i]
            for l in 0..<lanes { overlap[o &+ i &* 32 &+ l] = next[l] }
            put(old * windows[w + i] - sum * windows[w + 9 + i], &rows, b, i, 0, lanes)
            put(old * windows[w + 9 + i] + sum * windows[w + i], &rows, b, 17 - i, 0, lanes)
        }
    }
    private static func short(_ x: borrowing Span<Float>, _ base: Int, _ b: Int, _ overlap: inout MutableSpan<Float>, _ c: Int, _ rows: inout MutableSpan<Float>, _ from: Int) {
        let at = base + b * 18, o = c * 9 * 32 + b
        var old = InlineArray<9, SIMD4<Float>>(repeating: .zero), out = InlineArray<18, SIMD4<Float>>(repeating: .zero)
        for i in 0..<9 { for l in from..<4 { old[i][l] = overlap[o &+ i &* 32 &+ l] } }
        for i in 0..<6 { out[i] = old[i] }
        let sines: SIMD3<Float> = [0.79335334, 0.92387953, 0.99144486], cosines: SIMD3<Float> = [0.60876143, 0.38268343, 0.13052619]
        // What the last three are when a block begins, and what they become.
        var rest: InlineArray<3, SIMD4<Float>> = [old[6], old[7], old[8]]
        func dct3(_ x0: SIMD4<Float>, _ x1: SIMD4<Float>, _ x2: SIMD4<Float>) -> InlineArray<3, SIMD4<Float>> {
            let m = x1 * 0.86602540, a = x0 - x2 * 0.5
            return [a + m, x0 + x2, a - m]
        }
        for w in 0..<3 {
            func v(_ i: Int) -> SIMD4<Float> { four(x, at + w + i) }
            let co = dct3(-v(0), v(6) + v(3), v(12) + v(9))
            var si = dct3(v(15), v(12) - v(9), v(6) - v(3))
            si[1] = -si[1]
            for i in 0..<3 {
                let sum = co[i] * cosines[i] + si[i] * sines[i], before = rest[i]
                rest[i] = co[i] * sines[i] - si[i] * cosines[i]
                let p = before * sines[2 - i] - sum * cosines[2 - i], q = before * cosines[2 - i] + sum * sines[2 - i]
                if w < 2 { out[6 + 6 * w + i] = p; out[6 + 6 * w + 5 - i] = q } else { old[i] = p; old[5 - i] = q }
            }
        }
        for i in 0..<3 { old[6 + i] = rest[i] }
        for i in 0..<9 { for l in from..<4 { overlap[o &+ i &* 32 &+ l] = old[i][l] } }
        for t in 0..<18 { put(out[t], &rows, b, t, from, 4) }
    }

    // MARK: - The first two layers

    private mutating func simple(_ bits: inout Bits, _ h: MPEGHeader, _ out: inout MutableSpan<Float>, _ start: Int) -> Bool {
        let channels = h.channels
        // For each group of bands: how many, how many bits say what they have, and which numbers those stand for.
        let books: InlineArray<7, InlineArray<16, UInt8>> = [
            [0, 17, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16], [0, 17, 18, 3, 19, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 16], [0, 17, 18, 3, 19, 4, 5, 16, 0, 0, 0, 0, 0, 0, 0, 0],
            [0, 17, 18, 16, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], [0, 17, 18, 19, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15], [0, 17, 18, 3, 19, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14],
            [0, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16],
        ]
        var groups = InlineArray<4, SIMD3<Int>>(repeating: .zero), bands = 32
        if h.layer == 1 { groups[0] = SIMD3(32, 4, 6) }
        else if h.version > 1 { groups = [SIMD3(4, 4, 5), SIMD3(7, 3, 4), SIMD3(19, 2, 4), .zero]; bands = 30 }
        else {
            let each = h.bitRate == 0 ? 192_000 : h.bitRate / channels
            if each < 56000 { groups = [SIMD3(2, 4, 4), SIMD3(10, 3, 4), .zero, .zero]; bands = h.rateIndex == 2 ? 12 : 8 }
            else { groups = [SIMD3(3, 4, 0), SIMD3(8, 4, 1), SIMD3(12, 3, 2), SIMD3(7, 2, 3)]; bands = each >= 96000 && h.rateIndex != 1 ? 30 : 27 }
        }
        let separate = channels == 1 ? 0 : h.mode == 1 ? min(h.joint * 4 + 4, bands) : bands
        var kinds = InlineArray<64, Int>(repeating: 0), parts = kinds, group = 0, left = groups[0].x
        for b in 0..<bands {
            if left == 0 { group += 1; left = groups[group].x }
            left -= 1
            let g = groups[group]
            kinds[b * 2] = Int(books[g.z][bits.take(g.y)])
            if channels == 2 { kinds[b * 2 + 1] = b < separate ? Int(books[g.z][bits.take(g.y)]) : kinds[b * 2] }
        }
        for i in 0..<bands * 2 where kinds[i] != 0 { parts[i] = h.layer == 1 ? 2 : bits.take(2) }
        // How loud each band is in each third.
        var scales = InlineArray<64, SIMD3<Float>>(repeating: .zero)
        func steps(_ kind: Int) -> Int { kind < 17 ? 1 << kind - 1 : 2 << (kind - 17) + 1 }
        for i in 0..<bands * 2 where kinds[i] != 0 {
            func level(_ bits: inout Bits) -> Float {
                let v = bits.take(6), third = v % 3 == 0 ? 1.0 : v % 3 == 1 ? 0.7937005259840998 : 0.6299605249474366
                return Float(Double(sign: .plus, exponent: 2 - v / 3, significand: third) / Double(steps(kinds[i])))
            }
            switch parts[i] {
            case 0: scales[i] = SIMD3(level(&bits), level(&bits), level(&bits))
            case 1: let a = level(&bits); scales[i] = SIMD3(a, a, level(&bits))
            case 2: scales[i] = SIMD3(repeating: level(&bits))
            default: let a = level(&bits), b = level(&bits); scales[i] = SIMD3(a, b, b)
            }
        }
        let size = h.layer == 1 ? 1 : 3, all = h.layer == 1 ? 12 : 36
        // As many as synthesis takes at a time.
        var t = 0
        while t < all {
            for c in 0..<channels { for b in 0..<32 { for i in 0..<12 { synthesis[c].rows[b * Synthesis.width + Synthesis.past + i] = 0 } } }
            let third = h.layer == 1 ? 0 : t / 12
            for i in stride(from: 0, to: 12, by: size) {
                for b in 0..<bands {
                    for c in 0..<channels {
                        let kind = kinds[b * 2 + c]
                        if kind == 0 { continue }
                        // Above the last separate band, both have the same numbers.
                        if c == 1, b >= separate {
                            let r = scales[b * 2 + 1][third] / scales[b * 2][third]
                            for k in 0..<size { let i = b * Synthesis.width + Synthesis.past + i + k; synthesis[1].rows[i] = synthesis[0].rows[i] * r }
                            continue
                        }
                        let n = steps(kind), scale = scales[b * 2 + c][third], at = b * Synthesis.width + Synthesis.past + i
                        if kind < 17 { for k in 0..<size { synthesis[c].rows[at + k] = Float(bits.take(kind) - n / 2) * scale } }
                        else {
                            var v = bits.take(kind == 17 ? 5 : kind == 18 ? 7 : 10)
                            for k in 0..<size { synthesis[c].rows[at + k] = Float(v % n - n / 2) * scale; v /= n }
                        }
                    }
                }
            }
            for c in 0..<channels { synthesis[c].run(12, &out, start + t * 32 * channels + c, channels) }
            t += 12
        }
        return !bits.isShort
    }
}

/// Makes sound of 32 subbands.
struct Synthesis {
    /// How many old numbers each subband keeps, and how long a row is.
    static let past = 15, width = 15 + 20 + 1
    /// For each subband, what it was before and what it is now. After `run`, what it was is another sum of all of them.
    var rows = [Float](repeating: 0, count: 32 * Self.width)
    private var sums = [Float](repeating: 0, count: 33 * Self.width)
    private static let window: [Float] = MP3Tables.window.map { Float($0) / 65536 }
    /// One over twice the cosines, for each half of the transform.
    private static let halves: [Float] = [16, 8, 4, 2, 1].flatMap { n in (0..<n).map { i in Float(0.5 / sineAndCosine(.pi / Double(4 * n) * Double(2 * i + 1)).cosine) } }

    /// The sums over all subbands, multiplied with a cosine for each. Steps go from one half of `x` to the other, and end in the first.
    @inline(__always) private static func transform(_ x: inout InlineArray<64, SIMD4<Float>>, _ halves: borrowing Span<Float>) {
        var n = 32, table = 0, a = 0, b = 32
        // Halves of halves, until there is only one number.
        while n > 1 {
            let h = n / 2
            var s = 0
            while s < 32 {
                for i in 0..<h {
                    let p = x[a &+ s &+ i], q = x[a &+ s &+ n &- 1 &- i]
                    x[b &+ s &+ i] = p + q
                    x[b &+ s &+ h &+ i] = (p - q) * halves[table &+ i]
                }
                s &+= n
            }
            swap(&a, &b)
            table &+= h; n = h
        }
        n = 4
        // Pairs are in order already.
        while n <= 32 {
            let h = n / 2
            var s = 0
            while s < 32 {
                for i in 0..<h &- 1 {
                    x[b &+ s &+ 2 &* i] = x[a &+ s &+ i]
                    x[b &+ s &+ 2 &* i &+ 1] = x[a &+ s &+ h &+ i] + x[a &+ s &+ h &+ i &+ 1]
                }
                x[b &+ s &+ n &- 2] = x[a &+ s &+ h &- 1]
                x[b &+ s &+ n &- 1] = x[a &+ s &+ n &- 1]
                s &+= n
            }
            swap(&a, &b)
            n *= 2
        }
    }
    @inline(__always) private static func gather(_ x: inout InlineArray<64, SIMD4<Float>>, _ r: borrowing RawSpan, _ t: Int) {
        for b in 0..<32 { x[b] = r.load(fromByteOffset: (b &* width &+ past &+ t) &* 4, as: SIMD4<Float>.self) }
    }
    @inline(__always) private static func scatter(_ x: inout InlineArray<64, SIMD4<Float>>, _ s: consuming MutableSpan<Float>, _ t: Int) {
        var m = s.mutableBytes
        for b in 0..<32 { m.storeBytes(of: x[32 &+ b], toByteOffset: (b &* width &+ past &+ t) &* 4, as: SIMD4<Float>.self) }
    }
    /// Multiplies what the subbands were lately with the window, and adds it up.
    private static func sum(_ s: borrowing RawSpan, _ window: borrowing Span<Float>, _ count: Int, _ out: inout MutableSpan<Float>, _ start: Int, _ stride: Int) {
        for j in 0..<32 {
            // Of the 64 numbers that the standard keeps, half are the others with another sign.
            let a = j < 16 ? 16 &+ j : j == 16 ? 32 : 48 &- j, b = j <= 16 ? 16 &- j : j &- 16, sign: Float = j < 16 ? 1 : -1
            var k = InlineArray<16, Float>(repeating: 0)
            for i in 0..<8 { k[i] = sign * window[64 &* i &+ j]; k[8 &+ i] = -window[64 &* i &+ 32 &+ j] }
            var t = 0
            while t < count {
                let p = (a &* width &+ past &+ t) &* 4, q = (b &* width &+ past &+ t &- 1) &* 4
                // Eight at a time, but no more than there are.
                if t &+ 8 <= count {
                    var v = SIMD8<Float>.zero, w = v
                    for i in 0..<8 {
                        v.addProduct(s.load(fromByteOffset: p &- 8 &* i, as: SIMD8<Float>.self), k[i])
                        w.addProduct(s.load(fromByteOffset: q &- 8 &* i, as: SIMD8<Float>.self), k[8 &+ i])
                    }
                    v += w
                    for l in 0..<8 { out[start &+ ((t &+ l) &* 32 &+ j) &* stride] = v[l] }
                    t &+= 8
                    continue
                }
                var v = SIMD4<Float>.zero, w = v
                for i in 0..<8 {
                    v.addProduct(s.load(fromByteOffset: p &- 8 &* i, as: SIMD4<Float>.self), k[i])
                    w.addProduct(s.load(fromByteOffset: q &- 8 &* i, as: SIMD4<Float>.self), k[8 &+ i])
                }
                v += w
                for l in 0..<min(4, count &- t) { out[start &+ ((t &+ l) &* 32 &+ j) &* stride] = v[l] }
                t &+= 4
            }
        }
    }
    /// Makes 32 samples for each of `count` numbers of the subbands.
    mutating func run(_ count: Int, _ out: inout MutableSpan<Float>, _ start: Int, _ stride: Int) {
        let halves = Self.halves.span, window = Self.window.span
        var x = InlineArray<64, SIMD4<Float>>(repeating: .zero)
        for t in Swift.stride(from: 0, to: count, by: 4) {
            Self.gather(&x, rows.span.bytes, t)
            Self.transform(&x, halves)
            Self.scatter(&x, sums.mutableSpan, t)
        }
        Self.sum(sums.span.bytes, window, count, &out, start, stride)
        var m = sums.mutableSpan
        for b in 0..<32 { for i in 0..<Self.past { m[b &* Self.width &+ i] = m[b &* Self.width &+ i &+ count] } }
    }
}
