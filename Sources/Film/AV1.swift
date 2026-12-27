// Film/AV1.swift
// Decodes films of the format AV1.

import MediaBits

/// What is said once for a whole film.
struct AV1Film: Sendable, Equatable {
    var profile = 0, isStill = false, isShort = false, width = 0, height = 0, widthBits = 0, heightBits = 0
    /// Which parts of each picture belong to what is shown: one bit for each step in time, and then for each in size.
    var layers = 0
    /// How long numbers of pictures are, and how much of one is written, if they have any.
    var idBits = 0, idChangeBits = 0
    /// Whether the largest blocks have 128 pixels instead of 64.
    var isLarge = false
    // What blocks can have.
    var hasSmooth = false, softensEdges = false, hasFilledToo = false, hasMasks = false, hasBent = false, hasTwoFilters = false, weighsDistance = false, hasFields = false
    /// 2 is up to each picture.
    var screenTools = 2, wholeMotion = 2
    /// How many bits say when a picture is shown. 0 is that nobody says it.
    var orderBits = 0
    // What can happen to pictures in the end.
    var isStretched = false, isCleaned = false, isRepaired = false, hasGrain = false
    var bits = 8, isGray = false, hasOwnRed = false, colors = PictureColors()
    // When pictures are shown is said with so many bits, and only in some films.
    var timeBits = 0, delayBits = 0, removalBits = 0, hasTimes = false, points: [(layers: Int, hasModel: Bool)] = []

    static func == (a: Self, b: Self) -> Bool { a.width == b.width && a.height == b.height && a.bits == b.bits && a.isGray == b.isGray && a.isLarge == b.isLarge }

    /// How much later one picture is shown than another.
    @inline(__always) func distance(_ a: Int, _ b: Int) -> Int {
        if orderBits == 0 { return 0 }
        let d = a - b, m = 1 << (orderBits - 1)
        return d & (m - 1) - d & m
    }
}

/// How one picture became another, for all of it or a block: turned, made larger and moved.
struct Bend: Sendable, Equatable {
    /// Nothing, only moved, turned and made larger too, or anything that keeps lines parallel.
    enum Kind: UInt8, Sendable { case none, moved, turned, any }
    var kind = Kind.none
    var v: SIMD8<Int32> = [0, 0, 1 << 16, 0, 0, 1 << 16, 0, 0]
}

/// All that is said about a picture before its blocks, with what earlier ones said and still counts.
struct AV1Look: Sendable {
    /// What a part of the picture has of its own: how coarse numbers are, how much edges are softened, which picture it comes from, whether it has no
    /// numbers, and whether it moves as everything does.
    struct Segment: Sendable, Equatable {
        /// A bit for each that it has.
        var has: UInt8 = 0
        var values = SIMD8<Int16>.zero
        @inline(__always) func has(_ k: Int) -> Bool { has >> UInt8(k) & 1 == 1 }
        static let quality = 0, strength = 1, from = 5, isEmpty = 6, isGlobal = 7
    }
    /// 0 needs no others and is a start, 1 comes from others, 2 needs none, 3 is where films change over.
    var kind = 0
    var isAlone: Bool { kind & 1 == 0 }
    var isShown = false, canBeShown = false, isResilient = false
    /// Whether odds change while a picture is read.
    var adapts = true, keepsOdds = false
    var hasScreenTools = false, isWholeMotion = false, hasEighths = false, hasCopies = false
    /// How large it is, before it is stretched, and what it is stretched to. In blocks of 4 pixels it is always even.
    var width = 0, height = 0, fullWidth = 0, stretch = 8, across = 0, down = 0
    var order = 0
    /// When the pictures 1 to 7 are shown that it comes from, and a bit for each that is shown later.
    var orders = SIMD8<Int32>.zero, areLater: UInt8 = 0
    /// What is between pixels: usual, soft, sharp, a line, or 4 if each block says so.
    var filter = 0, bends = false, hasBent = false, hasFields = false
    // Where tiles begin, in blocks of 4 pixels, and which one teaches others its odds.
    var columns: [Int] = [], rows: [Int] = [], teacher = 0, sizeBytes = 4
    // How coarse numbers are, with the changes for averages and for the two colours.
    var quality = 0, firstChange = 0, colorFirst = SIMD2(0, 0), colorOther = SIMD2(0, 0)
    /// Which matrices make some numbers coarser than others, for each plane. 15 is none.
    var matrices = SIMD3<UInt8>(15, 15, 15)
    var hasSegments = false, readsMap = false, guessesMap = false, readsSegmentFirst = false, lastSegment = 0
    var segments = InlineArray<8, Segment>(repeating: Segment())
    /// How much blocks change how coarse numbers are and how much edges are softened, as a power of 2, or -1 if they can't.
    var qualityStep = -1, strengthStep = -1, hasStrengths = false
    /// A bit for each segment without any loss.
    var lossless: UInt8 = 0
    var isLossless: Bool { lossless == 0xFF }
    /// How much edges are softened: those of brightness that stand, those that lie, and of each colour.
    var strengths = SIMD4<UInt8>.zero, sharpness = 0, changesStrength = true, forPictures: SIMD8<Int8> = [1, 0, 0, 0, -1, 0, -1, -1], forModes = SIMD2<Int8>.zero
    /// How a picture is cleaned: how strongly along edges and beside them, for brightness and colours, in up to eight ways.
    var damping = 3, cleanBits = 0, cleans = false, cleaning = InlineArray<8, SIMD4<UInt8>>(repeating: .zero)
    /// How each plane is repaired: not at all, in one way or another, or as each part says. And how large those parts are, as a power of 2.
    var repairs = SIMD3<UInt8>.zero, repairSizes = SIMD2(6, 6)
    /// Whether blocks choose how large transforms are, and whether there are only few kinds.
    var choosesSizes = false, hasFewKinds = false
    var canBeBoth = false, both: SIMD2<Int8>? = nil
    var bend = InlineArray<8, Bend>(repeating: Bend())
    var grain: AV1Grain? = nil

    /// How coarse numbers are in a segment.
    func quality(_ segment: Int, _ base: Int) -> Int { hasSegments && segments[segment].has(Segment.quality) ? min(max(base + Int(segments[segment].values[0]), 0), 255) : base }
}

/// Noise that is added to a picture before it is seen, since it was taken away before.
struct AV1Grain: Sendable {
    /// Lines of how strong it is, by how bright a pixel is: for brightness and both colours.
    var points: InlineArray<3, [SIMD2<UInt8>]> = [[], [], []]
    var seed = 0, followsBrightness = false, scale = 8, reach = 0, factorShift = 6, shift = 0, overlaps = false, isNarrow = false
    var factors: InlineArray<3, [Int8]> = [[], [], []]
    /// How brightness and the colour itself decide how strong it is for a colour.
    var mix: InlineArray<2, SIMD3<Int32>> = [.zero, .zero]
}

/// What there is to do for a picture.
struct AV1Job: Sendable {
    let film: AV1Film, look: AV1Look, data: [UInt8], tiles: [Range<Int>], frame: Frame
    /// The seven pictures it can be made from.
    let others: [Frame]
    /// What was read of earlier pictures: the odds that this one begins with, and in which segments they were.
    let odds: Frame?, map: Frame?
    /// Those of which it is known how they moved, and that is used here: which one of the seven it is, whether it is earlier, and for each when those were shown
    /// that it came from.
    struct Field: Sendable { let frame: Frame, from: Int, isEarlier: Bool, orders: SIMD8<Int32> }
    let fields: [Field]
}

/// Finds out what there is to do for each picture. `AV1Maker` makes them.
struct AV1Decoder: ~Copyable {
    private struct Kept { let frame: Frame, look: AV1Look, film: AV1Film }
    private var film: AV1Film?, kept = [Kept?](repeating: nil, count: 8), ids = [Int](repeating: 0, count: 8), id = 0
    // The picture that is just being read, as long as tiles are missing.
    private var look: AV1Look?, tiles: [Range<Int>] = [], others: [Frame] = [], slots = 0, primary = 7
    private var finished: [Picture] = [], jobs: [FilmJob] = [], count: Int32 = 0

    init() {}
    mutating func restart() {
        // What is said once isn't always said again.
        let film = film
        self = Self()
        self.film = film
    }
    /// What was said about its colours.
    var colors: PictureColors? { film?.colors }
    mutating func next() -> Picture? { finished.isEmpty ? nil : finished.removeFirst() }
    mutating func nextJob() -> FilmJob? { jobs.isEmpty ? nil : jobs.removeFirst() }

    /// Reads what a file has for one time: some pieces, of which each says how long it is.
    mutating func decode(_ data: [UInt8], _ r: Range<Int>, time: Int) throws(MediaError) {
        var at = r.lowerBound, shown: [Picture] = []
        while at < r.upperBound {
            var b = Bits(data.span.bytes.extracting(at..<r.upperBound))
            if b.flag() { throw .damaged }
            let kind = b.take(4), hasLayer = b.flag(), hasSize = b.flag()
            b.skip(1)
            var layer = 0
            if hasLayer { layer = 1 << b.take(3); layer |= 256 << b.take(2); b.skip(3) }
            var size = r.upperBound - at - b.position / 8
            if hasSize {
                size = 0
                for i in 0..<8 { let v = b.take(8); size |= (v & 127) << (7 * i); if v < 128 { break } }
            }
            let start = at + b.position / 8
            guard !b.isShort, size >= 0, start + size <= r.upperBound else { throw .short }
            let body = start..<start + size
            at = body.upperBound
            if kind != 1, kind != 2, let film, film.layers != 0, hasLayer, film.layers & layer != layer { continue }
            switch kind {
            case 1:
                let f = try Self.film(data.span.bytes.extracting(body))
                // Another film begins.
                if let film, film != f { kept = [Kept?](repeating: nil, count: 8) }
                film = f
            case 3, 6, 7:
                // The start of a picture can be there twice.
                if look != nil { break }
                var b = Bits(data.span.bytes.extracting(body))
                if let p = try picture(&b, time) { shown.append(p) }
                if kind == 6, look != nil {
                    b.align()
                    if let p = try tiles(data, body.lowerBound + b.position / 8..<body.upperBound, time) { shown.append(p) }
                }
            case 4: if look != nil, let p = try tiles(data, body, time) { shown.append(p) }
            default: break
            }
        }
        // Of several sizes only the largest is shown.
        if let film, (film.layers >> 8).nonzeroBitCount > 1, let last = shown.last { finished.append(last) } else { finished += shown }
    }

    // MARK: - What is said about a film

    /// Reads what is said once.
    static func film(_ d: RawSpan) throws(MediaError) -> AV1Film {
        var b = Bits(d), f = AV1Film()
        f.profile = b.take(3); f.isStill = b.flag(); f.isShort = b.flag()
        guard f.profile < 3 else { throw .unsupported }
        if f.isShort { b.skip(5) } else {
            var hasModel = false
            if b.flag() {
                b.skip(32); b.skip(32)
                let isEqual = b.flag()
                if isEqual { var n = 0; while !b.flag(), n < 32 { n += 1 }; b.skip(n) }
                hasModel = b.flag()
                if hasModel { f.delayBits = b.take(5) + 1; b.skip(32); f.removalBits = b.take(5) + 1; f.timeBits = b.take(5) + 1; f.hasTimes = !isEqual }
            }
            let hasDelay = b.flag(), n = b.take(5) + 1
            for _ in 0..<n {
                let layers = b.take(12)
                if b.take(5) > 7 { b.skip(1) }
                let model = hasModel && b.flag()
                if model { b.skip(2 * f.delayBits + 1) }
                if hasDelay, b.flag() { b.skip(4) }
                f.points.append((layers, model))
            }
            f.layers = f.points[0].layers
        }
        f.widthBits = b.take(4) + 1; f.heightBits = b.take(4) + 1
        f.width = b.take(f.widthBits) + 1; f.height = b.take(f.heightBits) + 1
        if !f.isShort, b.flag() { f.idChangeBits = b.take(4) + 2; f.idBits = f.idChangeBits + b.take(3) + 1 }
        f.isLarge = b.flag(); f.hasSmooth = b.flag(); f.softensEdges = b.flag()
        if !f.isShort {
            f.hasFilledToo = b.flag(); f.hasMasks = b.flag(); f.hasBent = b.flag(); f.hasTwoFilters = b.flag()
            let hasOrder = b.flag()
            if hasOrder { f.weighsDistance = b.flag(); f.hasFields = b.flag() }
            f.screenTools = b.flag() ? 2 : b.take(1)
            f.wholeMotion = f.screenTools > 0 ? b.flag() ? 2 : b.take(1) : 2
            if hasOrder { f.orderBits = b.take(3) + 1 }
        }
        f.isStretched = b.flag(); f.isCleaned = b.flag(); f.isRepaired = b.flag()
        let isFine = b.flag()
        f.bits = f.profile == 2 && isFine ? b.flag() ? 12 : 10 : isFine ? 10 : 8
        f.isGray = f.profile == 1 ? false : b.flag()
        if b.flag() { f.colors.primaries = b.take(8); f.colors.transfer = b.take(8); f.colors.matrix = b.take(8) }
        if f.isGray { f.colors.isFull = b.flag() } else {
            // Colours for every pixel or every other one aren't there yet.
            if f.colors.primaries == 1, f.colors.transfer == 13, f.colors.matrix == 0 { throw .unsupported }
            f.colors.isFull = b.flag()
            if f.profile == 1 { throw .unsupported }
            if f.profile == 2 { guard f.bits == 12, b.flag(), b.flag() else { throw .unsupported } }
            b.skip(2)
            f.hasOwnRed = b.flag()
        }
        f.hasGrain = b.flag()
        if b.isShort { throw .short }
        return f
    }

    // MARK: - What is said about a picture

    /// Reads all that comes before the blocks. Returns a picture if one is only shown again. Otherwise `look` says what is about to come.
    private mutating func picture(_ b: inout Bits, _ time: Int) throws(MediaError) -> Picture? {
        guard let film else { return nil }
        var l = AV1Look()
        if film.isShort { l.isShown = true; l.isResilient = true } else {
            if b.flag() {
                let i = b.take(3)
                if film.hasTimes { b.skip(film.timeBits) }
                b.skip(film.idBits)
                guard let f = kept[i], !b.isShort else { return nil }
                // Whoever jumps to such a picture can go on from there, as if it were just read.
                if f.look.kind == 0 { let id = ids[i]; for k in 0..<8 { kept[k] = f; ids[k] = id } }
                return shown(f.frame, f.look, f.film, time)
            }
            l.kind = b.take(2); l.isShown = b.flag()
            if l.isShown, film.hasTimes { b.skip(film.timeBits) }
            l.canBeShown = l.isShown ? l.kind != 0 : b.flag()
            l.isResilient = l.kind == 3 || l.kind == 0 && l.isShown || b.flag()
        }
        let isStart = l.kind == 0 && l.isShown
        if isStart { for i in 0..<8 { kept[i] = nil } }
        l.adapts = !b.flag()
        l.hasScreenTools = film.screenTools == 2 ? b.flag() : film.screenTools == 1
        if l.hasScreenTools { l.isWholeMotion = film.wholeMotion == 2 ? b.flag() : film.wholeMotion == 1 }
        if l.isAlone { l.isWholeMotion = true }
        if film.idBits > 0 { id = b.take(film.idBits) }
        let hasOwnSize = l.kind == 3 || !film.isShort && b.flag()
        l.order = b.take(film.orderBits)
        primary = l.isAlone || l.isResilient ? 7 : b.take(3)
        if film.removalBits > 0, b.flag() {
            // Only for those that are decoded at all.
            for p in film.points where p.hasModel && (p.layers == 0 || p.layers & 0x101 == 0x101) { b.skip(film.removalBits) }
        }
        slots = l.kind == 3 || isStart ? 0xFF : b.take(8)
        if !l.isAlone || slots != 0xFF, l.isResilient, film.orderBits > 0 {
            for i in 0..<8 { let o = b.take(film.orderBits); if let k = kept[i], k.look.order != o { kept[i] = nil } }
        }
        others = []
        var sources: [Kept] = []
        if l.isAlone {
            size(&b, &l, film, isOwn: hasOwnSize)
            if b.flag() { b.skip(32) }
            if l.hasScreenTools, l.width == l.fullWidth { l.hasCopies = b.flag() }
        } else {
            var from = [Int](repeating: -1, count: 7)
            let isShort = film.orderBits > 0 && b.flag()
            if isShort { from[0] = b.take(3); from[3] = b.take(3); guess(&from, l.order, film) }
            for i in 0..<7 {
                if !isShort { from[i] = b.take(3) }
                if film.idBits > 0 { b.skip(film.idChangeBits) }
            }
            for i in from {
                guard i >= 0, let k = kept[i] else { return nil }
                guard k.film.bits == film.bits, k.film.isGray == film.isGray else { throw .damaged }
                sources.append(k)
            }
            others = sources.map({ $0.frame })
            var isFound = false
            if hasOwnSize, !l.isResilient {
                for k in sources where !isFound && b.flag() { l.fullWidth = k.look.fullWidth; l.height = k.look.height; isFound = true }
            }
            if isFound { stretch(&b, &l, film) } else {
                size(&b, &l, film, isOwn: hasOwnSize)
                if b.flag() { b.skip(32) }
            }
            // No picture is more than twice as large or sixteen times smaller than what is made from it.
            for k in sources where 2 * l.width < k.look.fullWidth || 2 * l.height < k.look.height || l.width > 16 * k.look.fullWidth || l.height > 16 * k.look.height { throw .damaged }
            l.hasEighths = !l.isWholeMotion && b.flag()
            l.filter = b.flag() ? 4 : b.take(2)
            l.bends = b.flag()
            l.hasFields = !l.isResilient && film.hasFields && b.flag()
            for i in 0..<7 {
                l.orders[i + 1] = Int32(sources[i].look.order)
                if film.distance(sources[i].look.order, l.order) > 0 { l.areLater |= 2 << UInt8(i) }
            }
        }
        // The largest that the format has levels for, and some more.
        guard l.fullWidth * l.height <= 35_651_584 * 2 else { throw .unsupported }
        l.keepsOdds = film.isShort || !l.adapts || b.flag()
        var before: AV1Look?
        if primary < 7 {
            let k = sources[primary].look
            before = k
            l.forPictures = k.forPictures; l.forModes = k.forModes; l.segments = k.segments
        }
        try readTiles(&b, &l, film)
        readQuality(&b, &l, film)
        readSegments(&b, &l)
        if l.quality > 0, b.flag() {
            l.qualityStep = b.take(2)
            if !l.hasCopies, b.flag() { l.strengthStep = b.take(2); l.hasStrengths = b.flag() }
        }
        if l.firstChange == 0, l.colorFirst == .zero, l.colorOther == .zero { for i in 0..<8 where l.quality(i, l.quality) == 0 { l.lossless |= 1 << UInt8(i) } }
        readSoftening(&b, &l, film)
        l.choosesSizes = !l.isLossless && b.flag()
        l.canBeBoth = !l.isAlone && b.flag()
        if l.canBeBoth, film.orderBits > 0, let both = both(l, film), b.flag() { l.both = both }
        l.hasBent = !l.isAlone && !l.isResilient && film.hasBent && b.flag()
        l.hasFewKinds = b.flag()
        if !l.isAlone { readBends(&b, &l, before) }
        if film.hasGrain, l.isShown || l.canBeShown { l.grain = try readGrain(&b, l, film) }
        if b.isShort { throw .short }
        look = l
        tiles = []
        return nil
    }
    @_lifetime(b: copy b)
    private func size(_ b: inout Bits, _ l: inout AV1Look, _ film: AV1Film, isOwn: Bool) {
        l.fullWidth = isOwn ? b.take(film.widthBits) + 1 : film.width; l.height = isOwn ? b.take(film.heightBits) + 1 : film.height
        stretch(&b, &l, film)
    }
    @_lifetime(b: copy b)
    private func stretch(_ b: inout Bits, _ l: inout AV1Look, _ film: AV1Film) {
        l.stretch = film.isStretched && b.flag() ? b.take(3) + 9 : 8
        l.width = (l.fullWidth * 8 + l.stretch / 2) / l.stretch
        l.across = 2 * ((l.width + 7) >> 3); l.down = 2 * ((l.height + 7) >> 3)
    }
    /// Finds the pictures that are used if only two of them are said, by when they are shown.
    private func guess(_ from: inout [Int], _ order: Int, _ film: AV1Film) {
        let at = (0..<8).map { film.distance(kept[$0]?.look.order ?? 0, order) }
        var isUsed = [Bool](repeating: false, count: 8)
        isUsed[from[0]] = true; isUsed[from[3]] = true
        /// Of all that are still there and shown before or after this one, the last or the first.
        func find(later: Bool, last: Bool) -> Int? {
            var best: Int?
            for i in 0..<8 where !isUsed[i] && (at[i] >= 0) == later { if let b = best { if last ? at[i] >= at[b] : at[i] < at[b] { best = i } } else { best = i } }
            return best
        }
        func use(_ i: Int?, _ k: Int) { if let i { from[k] = i; isUsed[i] = true } }
        use(find(later: true, last: true), 6); use(find(later: true, last: false), 4); use(find(later: true, last: false), 5)
        for k in [1, 2, 4, 5, 6] where from[k] < 0 { use(find(later: false, last: true), k) }
        var first = 0
        for i in 1..<8 where at[i] < at[first] { first = i }
        for k in 0..<7 where from[k] < 0 { from[k] = first }
    }
    /// The nearest two pictures, before and after, or both before.
    private func both(_ l: AV1Look, _ film: AV1Film) -> SIMD2<Int8>? {
        let at = (1..<8).map { film.distance(Int(l.orders[$0]), l.order) }
        var before: Int?, after: Int?
        for i in 0..<7 {
            if at[i] < 0 { if before == nil || at[i] > at[before!] { before = i } } else if at[i] > 0 { if after == nil || at[i] < at[after!] { after = i } }
        }
        guard let before else { return nil }
        if after == nil { for i in 0..<7 where at[i] < at[before] { if after == nil || at[i] > at[after!] { after = i } } }
        guard let after else { return nil }
        return SIMD2(Int8(min(before, after) + 1), Int8(max(before, after) + 1))
    }
    @_lifetime(b: copy b)
    private func readTiles(_ b: inout Bits, _ l: inout AV1Look, _ film: AV1Film) throws(MediaError) {
        let shift = film.isLarge ? 5 : 4, wide = (l.across + 1 << shift - 1) >> shift, high = (l.down + 1 << shift - 1) >> shift
        func log(_ size: Int, _ all: Int) -> Int { var k = 0; while size << k < all { k += 1 }; return k }
        let widest = 1024 >> shift, largest = (4096 * 2304) >> (2 * shift + 4), least = log(widest, wide), all = max(least, log(largest, wide * high))
        /// Reads a number below another one with as few bits as possible.
        @_lifetime(b: copy b)
        func below(_ n: Int, _ b: inout Bits) -> Int {
            var w = 0
            while n >> w > 0 { w += 1 }
            let m = 1 << w - n, v = b.take(w - 1)
            return v < m ? v : v << 1 - m + b.take(1)
        }
        if b.flag() {
            var c = least
            while c < log(1, min(wide, 64)), b.flag() { c += 1 }
            l.columns = stride(from: 0, to: wide, by: (wide + 1 << c - 1) >> c).map { $0 << shift } + [l.across]
            var r = max(all - c, 0)
            while r < log(1, min(high, 64)), b.flag() { r += 1 }
            l.rows = stride(from: 0, to: high, by: (high + 1 << r - 1) >> r).map { $0 << shift } + [l.down]
        } else {
            var at = 0, most = 1
            while at < wide { l.columns.append(at << shift); let n = below(min(wide - at, widest), &b) + 1; most = max(most, n); at += n }
            l.columns.append(l.across)
            let area = all > 0 ? (wide * high) >> (all + 1) : wide * high, tallest = max(area / most, 1)
            at = 0
            while at < high { l.rows.append(at << shift); at += below(min(high - at, tallest), &b) + 1 }
            l.rows.append(l.down)
        }
        guard l.columns.count <= 65, l.rows.count <= 65 else { throw .damaged }
        let n = log(1, l.columns.count - 1) + log(1, l.rows.count - 1)
        if n > 0 { l.teacher = b.take(n); l.sizeBytes = b.take(2) + 1 }
        guard l.teacher < (l.columns.count - 1) * (l.rows.count - 1) else { throw .damaged }
    }
    @_lifetime(b: copy b)
    private static func signed(_ b: inout Bits, _ n: Int) -> Int { let v = b.take(n + 1); return v - (v >> n) << (n + 1) }
    @_lifetime(b: copy b)
    private func readQuality(_ b: inout Bits, _ l: inout AV1Look, _ film: AV1Film) {
        func change(_ b: inout Bits) -> Int { b.flag() ? Self.signed(&b, 6) : 0 }
        l.quality = b.take(8)
        l.firstChange = change(&b)
        if !film.isGray {
            let isOwn = film.hasOwnRed && b.flag()
            l.colorFirst = SIMD2(repeating: change(&b)); l.colorOther = SIMD2(repeating: change(&b))
            if isOwn { l.colorFirst.y = change(&b); l.colorOther.y = change(&b) }
        }
        if b.flag() {
            l.matrices.x = UInt8(b.take(4)); l.matrices.y = UInt8(b.take(4)); l.matrices.z = film.hasOwnRed ? UInt8(b.take(4)) : l.matrices.y
        }
    }
    @_lifetime(b: copy b)
    private func readSegments(_ b: inout Bits, _ l: inout AV1Look) {
        l.hasSegments = b.flag()
        if !l.hasSegments { l.segments = InlineArray(repeating: AV1Look.Segment()); return }
        var isNew = true
        l.readsMap = true
        if primary < 7 {
            l.readsMap = b.flag()
            if l.readsMap { l.guessesMap = b.flag() }
            isNew = b.flag()
        }
        if isNew {
            let bits: InlineArray<8, Int> = [8, 6, 6, 6, 6, 3, 0, 0], most: InlineArray<8, Int> = [255, 63, 63, 63, 63, 7, 0, 0]
            for i in 0..<8 {
                l.segments[i] = AV1Look.Segment()
                for k in 0..<8 where b.flag() {
                    l.segments[i].has |= 1 << UInt8(k)
                    l.segments[i].values[k] = Int16(k < 5 ? min(max(Self.signed(&b, bits[k]), -most[k]), most[k]) : b.take(bits[k]))
                }
            }
        }
        for i in 0..<8 where l.segments[i].has != 0 { l.lastSegment = i; if l.segments[i].has >= 32 { l.readsSegmentFirst = true } }
    }
    @_lifetime(b: copy b)
    private func readSoftening(_ b: inout Bits, _ l: inout AV1Look, _ film: AV1Film) {
        if l.isLossless || l.hasCopies { l.forPictures = [1, 0, 0, 0, -1, 0, -1, -1]; l.forModes = .zero } else {
            l.strengths.x = UInt8(b.take(6)); l.strengths.y = UInt8(b.take(6))
            if !film.isGray, l.strengths.x > 0 || l.strengths.y > 0 { l.strengths.z = UInt8(b.take(6)); l.strengths.w = UInt8(b.take(6)) }
            l.sharpness = b.take(3)
            l.changesStrength = b.flag()
            if l.changesStrength, b.flag() {
                for i in 0..<8 where b.flag() { l.forPictures[i] = Int8(Self.signed(&b, 6)) }
                for i in 0..<2 where b.flag() { l.forModes[i] = Int8(Self.signed(&b, 6)) }
            }
            if film.isCleaned {
                l.cleans = true
                l.damping = b.take(2) + 3; l.cleanBits = b.take(2)
                func strengths(_ b: inout Bits) -> SIMD2<UInt8> { let v = SIMD2(UInt8(b.take(4)), UInt8(b.take(2))); return SIMD2(v.x, v.y == 3 ? 4 : v.y) }
                for i in 0..<1 << l.cleanBits { l.cleaning[i].lowHalf = strengths(&b); if !film.isGray { l.cleaning[i].highHalf = strengths(&b) } }
            }
        }
        if !film.isRepaired || l.hasCopies || l.isLossless && l.width == l.fullWidth { return }
        for p in 0..<(film.isGray ? 1 : 3) { l.repairs[p] = ([0, 3, 1, 2] as InlineArray<4, UInt8>)[b.take(2)] }
        if l.repairs == .zero { return }
        let up = film.isLarge ? 1 + b.take(1) : b.flag() ? 1 + b.take(1) : 0, isHalf = (l.repairs.y > 0 || l.repairs.z > 0) && b.flag()
        l.repairSizes = SIMD2(6 + up, 6 + up - (isHalf ? 1 : 0))
    }
    /// Reads how all of a picture moved, compared to what is known from an earlier one.
    @_lifetime(b: copy b)
    private func readBends(_ b: inout Bits, _ l: inout AV1Look, _ before: AV1Look?) {
        /// Reads a number that is likely near another one.
        @_lifetime(b: copy b)
        func near(_ most: Int, _ r: Int, _ b: inout Bits) -> Int {
            let n = 2 * most + 1, r = r + most
            /// Counts from the middle, once up and once down.
            func away(_ v: Int, _ r: Int) -> Int { v > 2 * r ? v : v & 1 == 1 ? r - (v + 1) >> 1 : r + v >> 1 }
            var i = 0, low = 0, v = 0
            while true {
                let k = i > 0 ? 3 + i - 1 : 3, a = 1 << k
                if n <= low + 3 * a {
                    // One of the last ones, with as few bits as possible.
                    let m = n - low
                    var w = 0
                    while m >> w > 0 { w += 1 }
                    let few = 1 << w - m, u = b.take(w - 1)
                    v = (u < few ? u : u << 1 - few + b.take(1)) + low
                    break
                }
                if !b.flag() { v = b.take(k) + low; break }
                i += 1; low += a
            }
            return (2 * r <= n ? away(v, r) : n - 1 - away(v, n - 1 - r)) - most
        }
        for i in 1..<8 {
            guard b.flag() else { continue }
            let kind: Bend.Kind = b.flag() ? .turned : b.flag() ? .moved : .any, old = before?.bend[i].v ?? Bend().v
            var v = Bend().v
            func read(_ k: Int, _ b: inout Bits) {
                let isScale = k == 2 || k == 5, coarse = l.hasEighths ? 0 : 1
                let most = k > 1 ? 12 : kind == .moved ? 9 - coarse : 12, fine = k > 1 ? 15 : kind == .moved ? 3 - coarse : 6, one = isScale ? 1 << fine : 0
                v[k] = Int32(near(1 << most, Int(old[k]) >> (16 - fine) - one, &b) << (16 - fine) + (isScale ? 1 << 16 : 0))
            }
            if kind != .moved {
                read(2, &b); read(3, &b)
                if kind == .any { read(4, &b); read(5, &b) } else { v[4] = -v[3]; v[5] = v[2] }
            }
            read(0, &b); read(1, &b)
            l.bend[i] = Bend(kind: kind, v: v)
        }
    }
    @_lifetime(b: copy b)
    private func readGrain(_ b: inout Bits, _ l: AV1Look, _ film: AV1Film) throws(MediaError) -> AV1Grain? {
        if !b.flag() { return nil }
        var g = AV1Grain()
        g.seed = b.take(16)
        if l.kind == 1, !b.flag() {
            guard var old = kept[b.take(3)]?.look.grain else { return nil }
            old.seed = g.seed
            return old
        }
        func points(_ n: Int, _ b: inout Bits) -> [SIMD2<UInt8>] { (0..<n).map { _ in SIMD2(UInt8(b.take(8)), UInt8(b.take(8))) } }
        g.points[0] = points(b.take(4), &b)
        g.followsBrightness = !film.isGray && b.flag()
        if !film.isGray, !g.followsBrightness, !g.points[0].isEmpty { for i in 1..<3 { g.points[i] = points(b.take(4), &b) } }
        guard g.points[0].count <= 14, g.points[1].count <= 10, g.points[2].count <= 10 else { throw .damaged }
        g.scale = b.take(2) + 8; g.reach = b.take(2)
        let n = 2 * g.reach * (g.reach + 1)
        func factors(_ n: Int, _ b: inout Bits) -> [Int8] { (0..<n).map { _ in Int8(b.take(8) - 128) } }
        if !g.points[0].isEmpty { g.factors[0] = factors(n, &b) }
        for i in 1..<3 where g.followsBrightness || !g.points[i].isEmpty { g.factors[i] = factors(n + (g.points[0].isEmpty ? 0 : 1), &b) }
        g.factorShift = b.take(2) + 6; g.shift = b.take(2)
        for i in 1..<3 where !g.points[i].isEmpty { let v = SIMD3(b.take(8), b.take(8), b.take(9)); g.mix[i - 1] = SIMD3(Int32(v.x) - 128, Int32(v.y) - 128, Int32(v.z) - 256) }
        g.overlaps = b.flag(); g.isNarrow = b.flag()
        return g
    }

    // MARK: - Tiles

    /// Finds where tiles are. With the last one, the picture is complete.
    private mutating func tiles(_ data: [UInt8], _ r: Range<Int>, _ time: Int) throws(MediaError) -> Picture? {
        guard let l = look, let film else { return nil }
        var b = Bits(data.span.bytes.extracting(r)), at = r.lowerBound
        let n = (l.columns.count - 1) * (l.rows.count - 1)
        var first = 0, last = n - 1
        if n > 1, b.flag() {
            var bits = 0
            while 1 << bits < l.columns.count - 1 { bits += 1 }
            var more = 0
            while 1 << more < l.rows.count - 1 { more += 1 }
            first = b.take(bits + more); last = b.take(bits + more)
        }
        b.align()
        at += b.position / 8
        guard first == tiles.count, last >= first, last < n else { look = nil; throw .damaged }
        for i in first...last {
            var size = r.upperBound - at
            if i < last {
                guard at + l.sizeBytes <= r.upperBound else { look = nil; throw .short }
                size = 1
                for k in 0..<l.sizeBytes { size += Int(data[at + k]) << (8 * k) }
                at += l.sizeBytes
            }
            guard size > 0, at + size <= r.upperBound else { look = nil; throw .short }
            tiles.append(at..<at + size)
            at += size
        }
        if tiles.count < n { return nil }
        look = nil
        return begin(l, film, data, time)
    }
    /// Everything about a picture is known: it can be made.
    private mutating func begin(_ l: AV1Look, _ film: AV1Film, _ data: [UInt8], _ time: Int) -> Picture? {
        let layout = PictureLayout(width: l.fullWidth, height: l.height, border: 80, room: 32)
        count += 1
        let frame = Frame(others.first { $0.layout == layout }?.layout ?? layout, number: count, order: Int(count), isRead: true)
        var fields: [AV1Job.Field] = []
        if l.hasFields {
            let sources = others.map { f in kept.first { $0?.frame === f }! }
            /// How others moved helps to guess how this one did, if they are as large.
            func add(_ i: Int, isEarlier: Bool) -> Bool {
                guard let k = sources[i - 1], !k.look.isAlone, k.look.across == l.across, k.look.down == l.down else { return false }
                fields.append(AV1Job.Field(frame: k.frame.reading!, from: i, isEarlier: isEarlier, orders: k.look.orders))
                return true
            }
            var left = 1
            if sources[0]!.look.orders[7] != l.orders[4] { _ = add(1, isEarlier: true) }
            for i in [5, 6, 7] where film.distance(Int(l.orders[i]), l.order) > 0 && (i < 7 || left >= 0) { if add(i, isEarlier: false) { left -= 1 } }
            if left >= 0 { _ = add(2, isEarlier: true) }
        }
        var map: Frame?
        if l.hasSegments, primary < 7, let k = kept.first(where: { [others, primary] in $0?.frame === others[primary] }) ?? nil, k.look.across == l.across, k.look.down == l.down { map = k.frame.reading }
        jobs.append(.av1(AV1Job(film: film, look: l, data: data, tiles: tiles, frame: frame, others: others, odds: primary < 7 ? others[primary].reading : nil, map: map, fields: fields)))
        for i in 0..<8 where slots >> i & 1 == 1 { kept[i] = Kept(frame: frame, look: l, film: film); ids[i] = id }
        return l.isShown ? shown(frame, l, film, time) : nil
    }
    private mutating func shown(_ f: Frame, _ l: AV1Look, _ film: AV1Film, _ time: Int) -> Picture {
        var frame = f
        if let g = l.grain {
            count += 1
            frame = Frame(f.layout, number: count, order: Int(count))
            jobs.append(.grain(GrainJob(grain: g, bits: film.bits, isGray: film.isGray, colors: film.colors, from: f, frame: frame)))
        }
        return Picture(width: l.fullWidth, height: l.height, time: time, colors: film.colors, bits: film.bits, colorBits: film.bits, frame: frame, left: 0, top: 0)
    }
}

/// Noise that is about to be added to a picture.
struct GrainJob: Sendable { let grain: AV1Grain, bits: Int, isGray: Bool, colors: PictureColors, from: Frame, frame: Frame }
