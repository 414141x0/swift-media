// Sound/Vorbis.swift
// Vorbis: a curve for how loud frequencies are, and what is left of them, in words of a dictionary that the file brings along.

import MediaBits

/// All that the headers of a stream say.
final class VorbisSettings: Sendable {
    let rate: Int, channels: Int
    /// Half of how many samples a short and a long block have.
    let short: Int, long: Int
    let books: [VorbisBook], floors: [VorbisFloor], residues: [VorbisResidue], mappings: [VorbisMapping]
    let modes: [(isLong: Bool, mapping: Int)], modeBits: Int
    /// The rising halves of the windows.
    let shortWindow: [Float], longWindow: [Float]

    init(_ first: RawSpan, setup d: RawSpan) throws(MediaError) {
        func isHeader(_ d: RawSpan, _ kind: UInt8) -> Bool { d.byteCount > 7 && d.load(fromByteOffset: 0, as: UInt64.self, .bigEndian) >> 8 == UInt64(kind) << 48 | 0x766F_7262_6973 }
        guard first.byteCount >= 30, isHeader(first, 1), d.byteCount > 8, isHeader(d, 5) else { throw .damaged }
        var b = LowBits(first, at: 88)
        channels = b.take(8); rate = b.take(32); b.position += 96
        let s = b.take(4), l = b.take(4)
        guard channels > 0, rate > 0, 6...13 ~= s, s...13 ~= l else { throw .damaged }
        if channels > 16 { throw .unsupported }
        short = 1 << (s - 1); long = 1 << (l - 1)
        b = LowBits(d, at: 56)

        var books: [VorbisBook] = []
        for _ in 0...b.take(8) { books.append(try VorbisBook(&b)) }
        for _ in 0...b.take(6) { if b.take(16) != 0 { throw .damaged } }
        var floors: [VorbisFloor] = []
        for _ in 0...b.take(6) { floors.append(try VorbisFloor(&b, books, short, long)) }
        var residues: [VorbisResidue] = []
        for _ in 0...b.take(6) { residues.append(try VorbisResidue(&b, books)) }
        var mappings: [VorbisMapping] = []
        for _ in 0...b.take(6) { mappings.append(try VorbisMapping(&b, channels, floors.count, residues.count)) }
        var modes: [(isLong: Bool, mapping: Int)] = []
        for _ in 0...b.take(6) {
            let isLong = b.flag(), kind = b.take(32), m = b.take(8)
            guard kind == 0, m < mappings.count else { throw .damaged }
            modes.append((isLong, m))
        }
        guard b.flag(), !b.isShort else { throw .damaged }
        self.books = books; self.floors = floors; self.residues = residues; self.mappings = mappings; self.modes = modes
        modeBits = bitCount(modes.count - 1)
        func window(_ n: Int) -> [Float] { (0..<n).map { let s = sineAndCosine((Double($0) + 0.5) / Double(n) * .pi / 2).sine; return Float(sineAndCosine(.pi / 2 * s * s).sine) } }
        shortWindow = window(short); longWindow = window(long)
    }
    /// The three headers in the way that Matroska files have them: how many there are, how long the first ones are, and all of them.
    convenience init(packed d: RawSpan) throws(MediaError) {
        guard d.byteCount > 3, d.load(fromByteOffset: 0, as: UInt8.self) == 2 else { throw .damaged }
        var i = 1, sizes = [0, 0]
        for k in 0..<2 { var v: UInt8 = 255; while v == 255, i < d.byteCount { v = d.load(fromByteOffset: i, as: UInt8.self); sizes[k] += Int(v); i += 1 } }
        guard i + sizes[0] + sizes[1] < d.byteCount else { throw .short }
        try self.init(d.extracting(i..<i + sizes[0]), setup: d.extracting((i + sizes[0] + sizes[1])...))
    }
    /// Half the size of the block in a packet, or 0 if there is none.
    func size(_ d: RawSpan) -> Int {
        guard d.byteCount > 0 else { return 0 }
        var b = LowBits(d)
        if b.flag() { return 0 }
        let m = b.take(modeBits)
        return m < modes.count ? modes[m].isLong ? long : short : 0
    }
}
/// How many bits a number has.
private func bitCount(_ v: Int) -> Int { Int.bitWidth - max(v, 0).leadingZeroBitCount }

/// Words, and what they stand for.
struct VorbisBook: Sendable {
    let size: Int
    /// For the next bits, which word they begin with and how long it is.
    private let quick: [UInt32]
    private static let width = 10
    /// Longer words in ascending order, their first bit highest.
    private let long: [(code: UInt32, word: UInt32, length: Int)]
    /// The numbers that each word stands for, if there are some.
    let vectors: [Float]

    init(_ b: inout LowBits) throws(MediaError) {
        guard b.take(24) == 0x56_4342 else { throw .damaged }
        size = b.take(16)
        let n = b.take(24)
        guard n > 0, n <= 1 << 18 else { throw .damaged }
        var lengths = [UInt8](repeating: 0, count: n)
        if b.flag() {
            var i = 0, l = b.take(5) + 1
            while i < n {
                let k = b.take(bitCount(n - i))
                guard i + k <= n, l <= 32, !b.isShort else { throw .damaged }
                for j in i..<i + k { lengths[j] = UInt8(l) }
                i += k; l += 1
            }
        } else {
            guard n <= b.bytes.byteCount * 8 else { throw .short }
            let isSparse = b.flag()
            for i in 0..<n where !isSparse || b.flag() { lengths[i] = UInt8(b.take(5) + 1) }
        }
        (quick, long) = try Self.words(lengths)

        let kind = b.take(4)
        if kind == 0 { vectors = []; return }
        vectors = try Self.vectors(&b, kind, n, size, lengths)
    }
    private static func vectors(_ b: inout LowBits, _ kind: Int, _ n: Int, _ size: Int, _ lengths: [UInt8]) throws(MediaError) -> [Float] {
        guard kind < 3, size > 0, n * size <= 1 << 22 else { throw .damaged }
        func real(_ v: Int) -> Float { Float(sign: v & 1 << 31 != 0 ? .minus : .plus, exponent: (v >> 21 & 1023) - 788, significand: Float(v & 0x1F_FFFF)) }
        let least = real(b.take(32)), step = real(b.take(32)), bits = b.take(4) + 1, adds = b.flag()
        var count = n * size
        if kind == 1 {
            // The most numbers of which all combinations have a word.
            func fits(_ r: Int) -> Bool { var p = 1; for _ in 0..<size { p *= r; if p > n { return false } }; return true }
            count = 1
            while fits(count + 1) { count += 1 }
        }
        guard count * bits <= b.bytes.byteCount * 8 else { throw .short }
        let numbers = (0..<count).map { _ in Float(b.take(bits)) * step + least }
        if b.isShort { throw .short }
        var all = [Float](repeating: 0, count: n * size)
        for i in 0..<n where lengths[i] > 0 {
            var last: Float = 0, by = 1
            for d in 0..<size {
                let v = numbers[kind == 1 ? i / by % count : i * size + d] + last
                all[i * size + d] = v
                if adds { last = v }
                if by <= n { by *= count }
            }
        }
        return all
    }
    /// Each word is the first one that is free for its length.
    private static func words(_ lengths: [UInt8]) throws(MediaError) -> ([UInt32], [(code: UInt32, word: UInt32, length: Int)]) {
        var quick = [UInt32](repeating: 0, count: 1 << width), long: [(code: UInt32, word: UInt32, length: Int)] = []
        // What is free, for each length at most one word.
        var free = InlineArray<33, UInt32>(repeating: 0), isFirst = true
        for (i, l) in lengths.enumerated() where l > 0 {
            var z = Int(l), code: UInt32 = 0
            if isFirst { for k in 1...z { free[k] = 1 << UInt32(32 - k) }; isFirst = false } else {
                while z > 0, free[z] == 0 { z -= 1 }
                if z == 0 { throw .damaged }
                code = free[z]; free[z] = 0
                if z < Int(l) { for k in (z + 1)...Int(l) { free[k] = code + 1 << UInt32(32 - k) } }
            }
            let low = code.bitSwapped
            if l <= width { for j in stride(from: Int(low), to: 1 << width, by: 1 << Int(l)) { quick[j] = UInt32(i) << 8 | UInt32(l) } } else { long.append((code, UInt32(i), Int(l))) }
        }
        // A single word is there whatever comes.
        if lengths.reduce(0, { $0 + ($1 > 0 ? 1 : 0) }) == 1, let e = quick.first(where: { $0 > 0 }) { for j in quick.indices { quick[j] = e } }
        return (quick, long.sorted { $0.code < $1.code })
    }
    /// The next word, or -1 if there is none.
    @inline(__always) func next(_ b: inout LowBits) -> Int {
        let a = b.ahead, e = quick.span[Int(truncatingIfNeeded: a & UInt64(1 &<< Self.width &- 1))]
        if e != 0 { b.position &+= Int(e & 255); return Int(e &>> 8) }
        return search(&b, UInt32(truncatingIfNeeded: a).bitSwapped)
    }
    private func search(_ b: inout LowBits, _ code: UInt32) -> Int {
        var i = 0, j = long.count
        while i < j { let m = (i + j) / 2; if long[m].code <= code { i = m + 1 } else { j = m } }
        guard i > 0 else { return -1 }
        let w = long[i - 1]
        guard w.length == 32 || (w.code ^ code) >> UInt32(32 - w.length) == 0 else { return -1 }
        b.position += w.length
        return Int(w.word)
    }
}
extension UInt32 {
    fileprivate var bitSwapped: UInt32 {
        var v = (self &>> 1) & 0x5555_5555 | (self & 0x5555_5555) &<< 1
        v = (v &>> 2) & 0x3333_3333 | (v & 0x3333_3333) &<< 2
        v = (v &>> 4) & 0x0F0F_0F0F | (v & 0x0F0F_0F0F) &<< 4
        return v.byteSwapped
    }
}

/// How the curve of a block is written.
enum VorbisFloor: Sendable {
    case lines(VorbisLines), filter(VorbisFilter)
    init(_ b: inout LowBits, _ books: [VorbisBook], _ short: Int, _ long: Int) throws(MediaError) {
        switch b.take(16) { case 0: self = .filter(try VorbisFilter(&b, books, short, long)); case 1: self = .lines(try VorbisLines(&b, books)); default: throw .damaged }
    }
}

/// A curve of straight lines, each point of which is guessed from two before it.
struct VorbisLines: Sendable {
    struct Kind: Sendable { var size = 0, bits = 0, main = 0, books: [Int] = [] }
    private(set) var parts: [Int] = [], kinds: [Kind] = [], step = 1, bits = 0, places: [Int] = []
    /// Which points are in ascending order, and for each point which two before it are next to it.
    private(set) var order: [Int] = [], around: [(low: Int, high: Int)] = []

    init(_ b: inout LowBits, _ books: [VorbisBook]) throws(MediaError) {
        parts = (0..<b.take(5)).map { _ in b.take(4) }
        for _ in 0..<(parts.max() ?? -1) + 1 {
            var k = Kind()
            k.size = b.take(3) + 1; k.bits = b.take(2)
            if k.bits > 0 { k.main = b.take(8) }
            k.books = (0..<1 << k.bits).map { _ in b.take(8) - 1 }
            guard k.main < books.count, k.books.allSatisfy({ $0 < books.count }) else { throw .damaged }
            kinds.append(k)
        }
        step = b.take(2) + 1; bits = b.take(4)
        places = [0, 1 << bits]
        for p in parts { for _ in 0..<kinds[p].size { places.append(b.take(bits)) } }
        guard places.count <= 65, !b.isShort else { throw .damaged }
        let x = places
        order = x.indices.sorted { x[$0] < x[$1] }
        for i in 1..<order.count where x[order[i]] == x[order[i - 1]] { throw .damaged }
        around = x.indices.map { i in
            var low = 0, high = 1
            for j in 0..<max(i, 2) { if x[j] < x[i], x[j] > x[low] { low = j }; if x[j] > x[i], x[j] < x[high] { high = j } }
            return (low, high)
        }
    }
    /// The heights of the points. Returns false if there is no sound.
    func read(_ b: inout LowBits, _ books: borrowing Span<VorbisBook>, _ y: inout InlineArray<65, Int32>) -> Bool {
        guard b.flag() else { return false }
        let range = [256, 128, 86, 64][step - 1], wide = bitCount(range - 1)
        y[0] = Int32(b.take(wide)); y[1] = Int32(b.take(wide))
        var at = 2
        for p in parts {
            let k = kinds[p], mask = 1 << k.bits - 1
            var c = k.bits > 0 ? books[k.main].next(&b) : 0
            if c < 0 { return false }
            for _ in 0..<k.size {
                let book = k.books[c & mask]
                c >>= k.bits
                var v = 0
                if book >= 0 { v = books[book].next(&b); if v < 0 { return false } }
                y[at] = Int32(truncatingIfNeeded: v); at += 1
            }
        }
        if b.isShort { return false }
        // From how much they differ from a guess to where they are. The highest bit is for those that lie on a line.
        for i in 2..<places.count {
            let (l, h) = around[i], y0 = Int(y[l] & 0x7FFF), y1 = Int(y[h] & 0x7FFF), v = Int(y[i])
            let far = abs(y1 - y0) * (places[i] - places[l]) / (places[h] - places[l]), guess = y1 < y0 ? y0 - far : y0 + far
            let up = range - guess, room = 2 * min(up, guess)
            if v == 0 { y[i] = Int32(guess) | 0x8000; continue }
            y[l] &= 0x7FFF; y[h] &= 0x7FFF
            let new = v >= room ? up > guess ? v - guess + guess : guess - v + up - 1 : v & 1 != 0 ? guess - (v + 1) / 2 : guess + v / 2
            y[i] = Int32(min(max(new, 0), range - 1))
        }
        return true
    }
    /// Multiplies numbers with the curve.
    func shape(_ y: InlineArray<65, Int32>, _ x: inout MutableSpan<Float>, _ at: Int, _ n: Int) {
        let loud = VorbisLines.loudness.span
        var x0 = 0, y0 = min(Int(y[0] & 0x7FFF) * step, 255)
        for k in 1..<order.count where y[order[k]] & 0x8000 == 0 {
            let i = order[k], x1 = places[i], y1 = min(Int(y[i]) * step, 255)
            // A line of whole numbers.
            let dx = x1 - x0, dy = y1 - y0, base = dy / dx, more = abs(dy) - abs(base) * dx, turn = dy < 0 ? base - 1 : base + 1, end = min(x1, n)
            var v = y0, e = 0, j = x0
            while j < end {
                x[at &+ j] *= loud[v & 255]
                e &+= more
                if e >= dx { e &-= dx; v &+= turn } else { v &+= base }
                j &+= 1
            }
            x0 = x1; y0 = y1
        }
        if x0 < n { let v = loud[y0 & 255]; for j in x0..<n { x[at &+ j] *= v } }
    }
    /// 256 steps up to 1, each a little more than half a decibel.
    private static let loudness: [Float] = (0..<256).map { Float(exponential(Double($0 - 255) * 0.0629619544)) }
}

/// A curve as a filter has it, which only the oldest files have.
struct VorbisFilter: Sendable {
    let order: Int, bits: Int, offset: Double, books: [Int]
    /// For each frequency of a short and a long block, the cosine of a place on a scale that is like that of ears.
    private let short: [Float], long: [Float]

    init(_ b: inout LowBits, _ all: [VorbisBook], _ s: Int, _ l: Int) throws(MediaError) {
        order = b.take(8)
        let rate = Double(b.take(16)), size = b.take(16)
        bits = b.take(6); offset = Double(b.take(8))
        books = (0...b.take(4)).map { _ in b.take(8) }
        guard order > 0, rate > 0, size > 0, bits <= 32, books.allSatisfy({ $0 < all.count && !all[$0].vectors.isEmpty }), !b.isShort else { throw .damaged }
        func bark(_ x: Double) -> Double { 13.1 * arcTangent(0.00074 * x) + 2.24 * arcTangent(0.0000000185 * x * x) + 0.0001 * x }
        func map(_ n: Int) -> [Float] {
            (0..<n).map { Float(sineAndCosine(.pi * Double(min(size - 1, Int(bark(rate * Double($0) / Double(2 * n)) * Double(size) / bark(rate / 2)))) / Double(size)).cosine) }
        }
        short = map(s); long = map(l)
    }
    /// How loud it is, and the cosines of the filter. Nothing if there is no sound.
    func read(_ b: inout LowBits, _ all: borrowing Span<VorbisBook>) -> (Double, [Float])? {
        let loud = b.take(bits)
        guard loud > 0 else { return nil }
        let k = b.take(bitCount(books.count))
        guard k < books.count else { return nil }
        var c: [Float] = [], last: Float = 0
        while c.count < order {
            let w = all[books[k]].next(&b), n = all[books[k]].size
            guard w >= 0, !b.isShort else { return nil }
            for d in 0..<n { c.append(all[books[k]].vectors[w * n + d] + last) }
            last = c[c.count - 1]
        }
        return (Double(loud) * offset / (Double(sign: .plus, exponent: bits, significand: 1) - 1), c.prefix(order).map { Float(sineAndCosine(Double($0)).cosine) })
    }
    func shape(_ f: (Double, [Float]), _ x: inout MutableSpan<Float>, _ at: Int, _ n: Int) {
        let map = n == short.count ? short : long
        var before: Float = 2, v: Float = 0
        for i in 0..<n {
            if map[i] != before {
                let w = map[i]
                var p: Float = 0.5, q: Float = 0.5
                for j in 0..<order { let d = 2 * (f.1[j] - w); if j & 1 == 0 { q *= d * d } else { p *= d * d } }
                if order & 1 != 0 { p *= 2 * (1 - w * w); q *= 0.5 } else { p *= 1 - w; q *= 1 + w }
                v = Float(exponential(0.11512925 * (f.0 / Double(max(p + q, 1e-30)).squareRoot() - offset)))
                before = w
            }
            x[at &+ i] *= v
        }
    }
}

/// What is left when the curve is taken away, in up to 8 turns that add to each other.
struct VorbisResidue: Sendable {
    let kind: Int, start: Int, end: Int, size: Int, classBook: Int
    /// For each kind of part and each turn the dictionary, or -1.
    let books: [Int], classes: Int

    init(_ b: inout LowBits, _ all: [VorbisBook]) throws(MediaError) {
        kind = b.take(16); start = b.take(24); end = b.take(24); size = b.take(24) + 1; classes = b.take(6) + 1; classBook = b.take(8)
        guard kind < 3, end >= start, classBook < all.count, all[classBook].size > 0 else { throw .damaged }
        let turns = (0..<classes).map { _ in let low = b.take(3); return b.flag() ? b.take(5) << 3 | low : low }
        books = turns.flatMap { t in (0..<8).map { t >> $0 & 1 != 0 ? b.take(8) : -1 } }
        guard books.allSatisfy({ $0 < all.count && ($0 < 0 || !all[$0].vectors.isEmpty) }), !b.isShort else { throw .damaged }
    }
    /// Adds the numbers of `count` rows of `n` ones, which are `stride` apart from `at` on. Those that are silent aren't in the file.
    func read(
        _ b: inout LowBits, _ all: borrowing Span<VorbisBook>, _ x: inout MutableSpan<Float>, _ at: Int, _ stride: Int, _ n: Int, _ count: Int, _ isSilent: InlineArray<16, Bool>, _ kinds: inout [UInt8]
    ) {
        let first = min(start, n), parts = (min(end, n) - first) / size, words = all[classBook].size
        guard parts > 0 else { return }
        if kinds.count < (parts + words) * count { kinds = [UInt8](repeating: 0, count: (parts + words) * count) }
        var kinds = kinds.mutableSpan
        let books = books.span
        for turn in 0..<8 {
            var p = 0
            while p < parts {
                if turn == 0 {
                    for r in 0..<count where !isSilent[r] {
                        var w = all[classBook].next(&b)
                        if w < 0 || b.isShort { return }
                        for k in Swift.stride(from: words - 1, through: 0, by: -1) { kinds[r * (parts + words) + p + k] = UInt8(w % classes); w /= classes }
                    }
                }
                for q in p..<min(p + words, parts) {
                    for r in 0..<count where !isSilent[r] {
                        let book = books[Int(kinds[r * (parts + words) + q]) * 8 + turn]
                        if book >= 0, !all[book].add(&b, &x, at + r * stride + first + q * size, size, isSpread: kind == 0) { return }
                    }
                }
                p += words
            }
        }
    }
}
extension VorbisBook {
    /// Adds what words stand for to `n` numbers. Returns false at the end of the packet.
    @inline(__always) fileprivate func add(_ b: inout LowBits, _ x: inout MutableSpan<Float>, _ at: Int, _ n: Int, isSpread: Bool) -> Bool {
        let v = vectors.span, size = size
        if isSpread {
            let step = n / size
            for i in 0..<step {
                let w = next(&b)
                if w < 0 || b.isShort { return false }
                for d in 0..<size { x[at &+ i &+ d &* step] += v[w &* size &+ d] }
            }
            return true
        }
        var i = 0
        while i < n {
            let w = next(&b)
            if w < 0 || b.isShort { return false }
            for d in 0..<min(size, n &- i) { x[at &+ i &+ d] += v[w &* size &+ d] }
            i &+= size
        }
        return true
    }
}

/// Which curve and which numbers a channel has, and which two channels are written as their loudness and how they differ.
struct VorbisMapping: Sendable {
    var pairs: [(loud: Int, angle: Int)] = [], groups: [Int], floors: [Int] = [], residues: [Int] = []
    init(_ b: inout LowBits, _ channels: Int, _ floorCount: Int, _ residueCount: Int) throws(MediaError) {
        guard b.take(16) == 0 else { throw .damaged }
        let n = b.flag() ? b.take(4) + 1 : 1
        if b.flag() {
            let bits = bitCount(channels - 1)
            for _ in 0...b.take(8) {
                let l = b.take(bits), a = b.take(bits)
                guard l != a, l < channels, a < channels else { throw .damaged }
                pairs.append((l, a))
            }
        }
        guard b.take(2) == 0 else { throw .damaged }
        groups = [Int](repeating: 0, count: channels)
        if n > 1 { for c in 0..<channels { groups[c] = b.take(4); if groups[c] >= n { throw .damaged } } }
        for _ in 0..<n {
            _ = b.take(8)
            let f = b.take(8), r = b.take(8)
            guard f < floorCount, r < residueCount else { throw .damaged }
            floors.append(f); residues.append(r)
        }
    }
}

/// Vorbis and Opus have the centre between the sides, and the low one last. Players want it as films have it. Says where each channel goes.
func playerPlaces(_ channels: Int) -> InlineArray<16, Int> {
    var p = InlineArray<16, Int> { $0 }
    let order = switch channels { case 3: [0, 2, 1]; case 5: [0, 2, 1, 3, 4]; case 6: [0, 2, 1, 4, 5, 3]; case 7: [0, 2, 1, 5, 6, 4, 3]; case 8: [0, 2, 1, 6, 7, 4, 5, 3]; default: [Int]() }
    for (c, k) in order.enumerated() { p[c] = k }
    return p
}

/// Decodes the packets of a stream, one after the other.
struct VorbisDecoder: ~Copyable {
    let settings: VorbisSettings
    private let short: Home<CosineTransform<512>>, long: Home<CosineTransform<512>>
    /// The numbers of each channel, and half of what the last block had for the time after it. The rest of that is the same in reverse.
    private var lines: [Float], rest: [Float], before = 0
    private var mixed: [Float] = [], kinds: [UInt8] = []

    init(_ s: VorbisSettings) {
        settings = s
        short = Home(CosineTransform(size: s.short)); long = Home(CosineTransform(size: s.long))
        lines = [Float](repeating: 0, count: s.channels * s.long); rest = [Float](repeating: 0, count: s.channels * s.long / 2)
    }

    /// Writes `count` samples of each channel, or as many as there are.
    mutating func decode(_ d: RawSpan, count: Int, into out: inout MutableSpan<Float>, at start: Int) -> Bool {
        let s = settings, n = s.size(d), channels = s.channels
        guard n > 0 else { return false }
        var b = LowBits(d, at: 1)
        let mode = s.modes[b.take(s.modeBits)], map = s.mappings[mode.mapping], all = s.books, books = all.span
        // What the windows around it are follows from the blocks themselves.
        if mode.isLong { b.position += 2 }
        do {
            var x = lines.mutableSpan
            for i in 0..<channels * n { x[i] = 0 }
            var heights = InlineArray<16, InlineArray<65, Int32>>(repeating: .init(repeating: 0)), filters = [(Double, [Float])?](repeating: nil, count: 16)
            var isSilent = InlineArray<16, Bool>(repeating: true)
            for c in 0..<channels {
                switch s.floors[map.floors[map.groups[c]]] {
                case .lines(let f): isSilent[c] = !f.read(&b, books, &heights[c])
                case .filter(let f): filters[c] = f.read(&b, books); isSilent[c] = filters[c] == nil
                }
            }
            let wasSilent = isSilent
            for p in map.pairs where !isSilent[p.loud] || !isSilent[p.angle] { isSilent[p.loud] = false; isSilent[p.angle] = false }
            for g in map.residues.indices {
                let r = s.residues[map.residues[g]]
                // Rows of the same group follow each other.
                var all = InlineArray<16, Int>(repeating: 0), k = 0
                for c in 0..<channels where map.groups[c] == g { all[k] = c; k += 1 }
                if k == 0 { continue }
                if r.kind == 2 {
                    // The numbers of all channels lie next to each other, as if there was only one.
                    if (0..<k).allSatisfy({ isSilent[all[$0]] }) { continue }
                    if mixed.count < channels * s.long { mixed = [Float](repeating: 0, count: channels * s.long) }
                    var m = mixed.mutableSpan
                    for i in 0..<k * n { m[i] = 0 }
                    r.read(&b, books, &m, 0, 0, k * n, 1, .init(repeating: false), &kinds)
                    if k == 1 { let c = all[0] * n; for i in 0..<n { x[c &+ i] = m[i] } }
                    else if k == 2 { let c = all[0] * n, e = all[1] * n; for i in 0..<n { x[c &+ i] = m[2 &* i]; x[e &+ i] = m[2 &* i &+ 1] } }
                    else { for j in 0..<k { let c = all[j] * n; for i in 0..<n { x[c &+ i] = m[i &* k &+ j] } } }
                } else if k == channels {
                    r.read(&b, books, &x, 0, n, n, k, isSilent, &kinds)
                } else {
                    // The rows aren't next to each other, so they are put there for a while.
                    if mixed.count < channels * s.long { mixed = [Float](repeating: 0, count: channels * s.long) }
                    var m = mixed.mutableSpan, silent = InlineArray<16, Bool>(repeating: true)
                    for i in 0..<k * n { m[i] = 0 }
                    for j in 0..<k { silent[j] = isSilent[all[j]] }
                    r.read(&b, books, &m, 0, n, n, k, silent, &kinds)
                    for j in 0..<k { let c = all[j] * n; for i in 0..<n { x[c &+ i] = m[j &* n &+ i] } }
                }
            }
            for p in map.pairs.reversed() { Self.part(&x, p.loud * n, p.angle * n, n) }
            for c in 0..<channels {
                if wasSilent[c] { for i in 0..<n { x[c &* n &+ i] = 0 }; continue }
                switch s.floors[map.floors[map.groups[c]]] {
                case .lines(let f): f.shape(heights[c], &x, c * n, n)
                case .filter(let f): if let v = filters[c] { f.shape(v, &x, c * n, n) }
                }
                if mode.isLong { long.value.run(&x, at: c * n) } else { short.value.run(&x, at: c * n) }
            }
        }
        join(n, count, &out, start)
        before = n
        return true
    }
    /// From how loud two are, and how they differ, to both.
    private static func part(_ x: inout MutableSpan<Float>, _ a: Int, _ b: Int, _ n: Int) {
        for i in 0..<n {
            let m = x[a &+ i], g = x[b &+ i], sum = m + g, less = m - g
            // Both have the larger one, and the sign of the other says which that is.
            let isUp = m > 0, isRight = g > 0
            x[a &+ i] = isRight ? m : isUp ? sum : less
            x[b &+ i] = isRight ? isUp ? less : sum : m
        }
    }
    /// Puts the end of the last block and the beginning of this one over each other.
    private mutating func join(_ n: Int, _ count: Int, _ out: inout MutableSpan<Float>, _ start: Int) {
        let channels = settings.channels, places = playerPlaces(channels), a = before, s = min(a, n), x = lines.span, half = settings.long / 2
        var rest = rest.mutableSpan
        let window = s == settings.long ? settings.longWindow : settings.shortWindow, w = window.span
        for c in 0..<channels {
            let y = c * n, old = c * half, place = start + places[c]
            if a > 0 {
                let middle = a / 2, last = min(count, a / 2 + n / 2)
                @inline(__always) func put(_ i: Int, _ v: Float, _ out: inout MutableSpan<Float>) { if i < last { out[place &+ i &* channels] = v } }
                for i in 0..<middle - s / 2 { put(i, -rest[old &+ middle &- 1 &- i], &out) }
                for j in 0..<s / 2 {
                    let up = w[s / 2 &+ j], down = w[s / 2 &- 1 &- j], p = -rest[old &+ j], q = x[y &+ n &- 1 &- j]
                    put(middle &+ j, p * down - q * up, &out)
                    put(middle &- 1 &- j, p * up + q * down, &out)
                }
                for i in s / 2..<max(n / 2, s / 2) { put(middle &+ i, -x[y &+ n &- 1 &- i], &out) }
            }
            for i in 0..<n / 2 { rest[old &+ i] = x[y &+ i] }
        }
    }
}
