// Film/VP9.swift
// Decodes films of the format VP9.

import MediaBits

/// All that is said about a picture before its blocks, with what earlier ones said and still counts.
struct VP9Look: Sendable {
    /// What a part of the picture has of its own, if it does.
    struct Segment: Sendable { var quality: Int?, strength: Int?, from: Int?, isEmpty = false }

    /// Whether it needs no others, and whether it is also the start of everything.
    var isKey = false, isAlone = false
    /// Whether it doesn't rely on what earlier pictures taught, and whether later ones learn from it.
    var isResilient = false, teaches = false
    /// How many bits each number has, and how large it is in pixels and in blocks of 8.
    var bits = 8, width = 0, height = 0, across = 0, down = 0
    /// Whether motion counts the other way, for the pictures 1 to 3.
    var isTurned = SIMD4<UInt8>.zero
    /// Whether motion has eighths of a pixel, and what is between pixels: usual, soft, sharp, from only two, or 4 if each block says so.
    var hasEighths = false, filter = 0
    // How much edges are softened, and how that depends on what a block is made from and how.
    var level = 0, sharpness = 0, hasChanges = false, forPictures = SIMD4(1, 0, -1, -1), forModes = SIMD2(0, 0)
    // How coarse numbers are, with the changes for averages, those of colours, and the rest of colours.
    var quality = 0, changes = SIMD3(0, 0, 0)
    var isLossless: Bool { quality == 0 && changes == .zero }
    var hasSegments = false, readsMap = false, guessesMap = false, areAbsolute = false
    var mapOdds = InlineArray<7, UInt8>(repeating: 255), guessOdds = InlineArray<3, UInt8>(repeating: 255), segments = InlineArray<8, Segment>(repeating: Segment())
    /// Into how many tiles it is cut, as powers of 2.
    var columns = 0, rows = 0
    /// Whether what was learned from the picture before counts more, since that needed no others.
    var learnsFast = false
    /// Where its odds are written, and its blocks.
    var head = 0..<0, body = 0..<0

    /// How coarse the averages and all other numbers are, of brightness and of colours.
    func steps(segment: Int) -> (SIMD2<Int32>, SIMD2<Int32>) {
        var q = quality
        if hasSegments, let own = segments[segment].quality { q = min(max(areAbsolute ? own : q + own, 0), 255) }
        let from = bits == 8 ? 0 : bits == 10 ? 256 : 512
        func step(_ table: [Int16], _ change: Int) -> Int32 { Int32(table[from + min(max(q + change, 0), 255)]) }
        return (SIMD2(step(VP9Tables.averageSteps, changes.x), step(VP9Tables.otherSteps, 0)), SIMD2(step(VP9Tables.averageSteps, changes.y), step(VP9Tables.otherSteps, changes.z)))
    }
    /// How much the edges of a block are softened.
    func level(segment: Int, from: Int, isStill: Bool) -> Int {
        var l = level
        if hasSegments, let own = segments[segment].strength { l = min(max(areAbsolute ? own : l + own, 0), 63) }
        if hasChanges { l = min(max(l + (forPictures[from] + (from == 0 ? 0 : forModes[isStill ? 0 : 1])) << (level >> 5), 0), 63) }
        return l
    }
    /// How large the parts of a picture are that say nothing about each other: where the tiles begin.
    static func tiles(_ n: Int, _ log: Int) -> [Int] { (0...1 << log).map { min((($0 * ((n + 7) >> 3)) >> log) << 3, n) } }
}

/// What there is to do for a picture.
struct VP9Job: Sendable {
    let look: VP9Look, data: [UInt8], frame: Frame
    /// The last picture, the golden and the alternate one.
    let others: [Frame]
    /// What was read of earlier pictures: the odds that this one begins with, how blocks moved, and in which segments they were.
    let odds: Frame?, moves: Frame?, map: Frame?
}

/// Finds out what there is to do for each picture. `VP9Maker` makes them.
struct VP9Decoder: ~Copyable {
    private var look = VP9Look(), colors = PictureColors()
    /// The pictures that later ones can be made from.
    private var kept = [(frame: Frame, look: VP9Look, colors: PictureColors)?](repeating: nil, count: 8)
    /// The pictures whose odds later ones begin with. Where there is none, it is those of the format.
    private var odds = [Frame?](repeating: nil, count: 4)
    private var last: Frame?, lastWasShown = false, map: Frame?
    private var finished: [Picture] = [], jobs: [VP9Job] = [], count: Int32 = 0

    init() {}
    mutating func restart() { self = Self() }
    /// The next picture that is shown. It may still have to be made.
    mutating func next() -> Picture? { finished.isEmpty ? nil : finished.removeFirst() }
    mutating func nextJob() -> VP9Job? { jobs.isEmpty ? nil : jobs.removeFirst() }

    /// Reads what a file has for one time: one picture, or several, of which only one is shown.
    mutating func decode(_ data: [UInt8], _ r: Range<Int>, time: Int) throws(MediaError) {
        guard let end = r.last else { return }
        let mark = Int(data[end]), n = mark & 7 + 1, bytes = mark >> 3 & 3 + 1, size = 2 + n * bytes
        if mark >> 5 == 6, r.count >= size, Int(data[end + 1 - size]) == mark {
            // Where the pictures end is written behind them.
            var at = r.lowerBound, p = end + 2 - size, shown: Picture?
            for _ in 0..<n {
                var s = 0
                for k in 0..<bytes { s |= Int(data[p]) << (8 * k); p += 1 }
                guard at + s <= end + 1 - size else { throw .short }
                if s > 0, let q = try picture(data, at..<at + s, time: time) { shown = q }
                at += s
            }
            if let shown { finished.append(shown) }
        } else if let q = try picture(data, r, time: time) { finished.append(q) }
    }

    /// Reads what is said about a picture. Returns it if it is shown.
    private mutating func picture(_ data: [UInt8], _ r: Range<Int>, time: Int) throws(MediaError) -> Picture? {
        var b = Bits(data.span.bytes.extracting(r))
        guard b.take(2) == 2 else { throw .damaged }
        let profile = b.take(1) | b.take(1) << 1
        // Colours for every pixel or every other one aren't there yet.
        guard profile == 0 || profile == 2 else { throw .unsupported }
        if b.flag() {
            // One that is there already. After a jump it may not be.
            guard let f = kept[b.take(3)] else { return nil }
            return shown(f.frame, f.look, f.colors, time)
        }
        var l = look, slots = 0xFF, isRead = false
        l.isKey = !b.flag()
        let isShown = b.flag()
        l.isResilient = b.flag()
        var reset = 0, others: [Frame] = [], colors = colors
        if l.isKey { l.isAlone = true } else {
            l.isAlone = isShown ? false : b.flag()
            if !l.isResilient { reset = b.take(2) }
        }
        if l.isAlone {
            guard b.take(24) == 0x498342 else { throw .damaged }
            if l.isKey || profile > 0 { try Self.read(&b, &colors, &l.bits, isFine: profile > 0) } else { colors = PictureColors(); colors.primaries = 6; colors.transfer = 6; colors.matrix = 6; l.bits = 8 }
            if !l.isKey { slots = b.take(8) }
        } else {
            slots = b.take(8)
            for i in 1..<4 {
                guard let f = kept[b.take(3)] else { return nil }
                l.isTurned[i] = UInt8(b.take(1))
                guard f.look.bits == l.bits else { throw .damaged }
                others.append(f.frame)
            }
            for f in others where !isRead && b.flag() { l.width = f.layout.width; l.height = f.layout.height; isRead = true }
        }
        if !isRead { l.width = b.take(16) + 1; l.height = b.take(16) + 1 }
        // How large it is to be seen doesn't matter here.
        if b.flag() { b.skip(32) }
        // The largest that the format has levels for.
        guard l.width * l.height <= 35_651_584, max(l.width, l.height) <= 32768 else { throw .unsupported }
        l.across = (l.width + 7) >> 3; l.down = (l.height + 7) >> 3
        if !l.isAlone {
            l.hasEighths = b.flag()
            l.filter = b.flag() ? 4 : [1, 0, 2, 3][b.take(2)]
        }
        var keepsOdds = false
        l.teaches = false
        if !l.isResilient { keepsOdds = b.flag(); l.teaches = !b.flag() }
        var slot = b.take(2)
        if l.isAlone || l.isResilient {
            // Nothing of what was before counts any more.
            l.forPictures = SIMD4(1, 0, -1, -1); l.forModes = .zero; l.areAbsolute = false; l.segments = InlineArray(repeating: VP9Look.Segment())
            map = nil
            if l.isKey || l.isResilient || reset == 3 { odds = [Frame?](repeating: nil, count: 4) } else if reset == 2 { odds[slot] = nil }
            slot = 0
        }
        l.level = b.take(6); l.sharpness = b.take(3); l.hasChanges = b.flag()
        if l.hasChanges, b.flag() {
            for i in 0..<4 where b.flag() { l.forPictures[i] = Self.signed(&b, 6) }
            for i in 0..<2 where b.flag() { l.forModes[i] = Self.signed(&b, 6) }
        }
        l.quality = b.take(8)
        for i in 0..<3 { l.changes[i] = b.flag() ? Self.signed(&b, 4) : 0 }
        Self.readSegments(&b, &l)
        let wide = (l.across + 7) >> 3
        l.columns = 0
        while 64 << l.columns < wide { l.columns += 1 }
        while wide >> (l.columns + 1) >= 4, b.flag() { l.columns += 1 }
        l.rows = b.take(1)
        if l.rows == 1 { l.rows += b.take(1) }
        let size = b.take(16)
        b.align()
        let at = r.lowerBound + b.position / 8
        guard !b.isShort, size > 0, at + size < r.upperBound else { throw .short }
        l.head = at..<at + size; l.body = at + size..<r.upperBound
        l.learnsFast = !l.isAlone && look.isKey

        let isSame = l.width == look.width && l.height == look.height, layout = isSame && last != nil ? last!.layout : PictureLayout(width: l.width, height: l.height, border: 80, room: 32)
        if !isSame { map = nil }
        count += 1
        let frame = Frame(layout, number: count, order: Int(count), isRead: true), read = frame.reading!
        let moves = !l.isResilient && !l.isAlone && isSame && lastWasShown && !look.isAlone ? last?.reading : nil
        jobs.append(VP9Job(look: l, data: data, frame: frame, others: others, odds: odds[slot], moves: moves, map: l.readsMap ? l.guessesMap ? map : nil : l.hasSegments ? map : nil))
        if l.readsMap { map = read }
        if keepsOdds { odds[slot] = read }
        for i in 0..<8 where slots >> i & 1 == 1 { kept[i] = (frame, l, colors) }
        look = l; self.colors = colors; last = frame; lastWasShown = isShown
        return isShown ? shown(frame, l, colors, time) : nil
    }
    private func shown(_ f: Frame, _ l: VP9Look, _ c: PictureColors, _ time: Int) -> Picture {
        Picture(width: l.width, height: l.height, time: time, colors: c, bits: l.bits, colorBits: l.bits, frame: f, left: 0, top: 0)
    }

    @_lifetime(b: copy b)
    private static func signed(_ b: inout Bits, _ n: Int) -> Int { let v = b.take(n); return b.flag() ? -v : v }
    /// Reads what the numbers of all following pictures mean.
    @_lifetime(b: copy b)
    private static func read(_ b: inout Bits, _ c: inout PictureColors, _ bits: inout Int, isFine: Bool) throws(MediaError) {
        bits = isFine ? b.flag() ? 12 : 10 : 8
        c = PictureColors()
        switch b.take(3) {
        case 1, 3: c.primaries = 6; c.transfer = 6; c.matrix = 6
        case 2: c.primaries = 1; c.transfer = 1; c.matrix = 1
        case 4: c.primaries = 7; c.transfer = 7; c.matrix = 7
        case 5: c.primaries = 9; c.transfer = 14; c.matrix = 9
        case 7: throw .unsupported
        default: break
        }
        c.isFull = b.flag()
    }
    @_lifetime(b: copy b)
    private static func readSegments(_ b: inout Bits, _ l: inout VP9Look) {
        l.hasSegments = b.flag(); l.readsMap = false; l.guessesMap = false
        if !l.hasSegments { return }
        l.readsMap = b.flag()
        if l.readsMap {
            for i in 0..<7 { l.mapOdds[i] = b.flag() ? UInt8(b.take(8)) : 255 }
            l.guessesMap = b.flag()
            for i in 0..<3 { l.guessOdds[i] = l.guessesMap && b.flag() ? UInt8(b.take(8)) : 255 }
        }
        if b.flag() {
            l.areAbsolute = b.flag()
            for i in 0..<8 {
                l.segments[i].quality = b.flag() ? signed(&b, 8) : nil
                l.segments[i].strength = b.flag() ? signed(&b, 6) : nil
                l.segments[i].from = b.flag() ? b.take(2) : nil
                l.segments[i].isEmpty = b.flag()
            }
        }
    }
}
