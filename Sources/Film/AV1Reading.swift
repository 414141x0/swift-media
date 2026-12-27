// Film/AV1Reading.swift
// Reads all that is said about the blocks of an AV1 picture, before any of it is drawn.

/// A piece of a picture that is made in one way. Places and sizes are in units of 4 pixels, and those of transforms and blocks are powers of 2.
struct AV1Block: Sendable {
    var x: UInt16 = 0, y: UInt16 = 0
    /// Which one of the 22 sizes it has, and which powers of 2 those are, across and down.
    var size: UInt8 = 0, logs = SIMD2<UInt8>.zero
    /// Whether it says how colours are, too. Of small ones only the last one does that, for all of them.
    var hasColor = false
    /// Whether there is something above and at the left in the same tile, for brightness and for colours.
    var hasUp = false, hasLeft = false, hasColorUp = false, hasColorLeft = false
    /// Whether it comes from other pictures, or from another place in this one, and whether there are no numbers for it.
    var isMoved = false, isCopy = false, isEmpty = false, skipsAll = false, isLossless = false
    var segment: UInt8 = 0
    /// How it is filled or moved, see `Way`, and how its colours are filled.
    var mode: UInt8 = 0, colorMode: UInt8 = 0, angle: Int8 = 0, colorAngle: Int8 = 0
    /// Which of 5 ways it is filled in from pixel to pixel, or 0.
    var smooth: UInt8 = 0
    /// How much its colours follow from brightness.
    var follows = SIMD2<Int8>.zero
    /// How many colours it has, and where they are.
    var palettes = SIMD2<UInt8>.zero, palette: Int32 = -1
    /// How large its transforms are, see `AV1Reader.sizes`.
    var transform: UInt8 = 0
    /// Which pictures it comes from: 1 to 7, 0 if it is filled, and -1 if there is no second one. And from how far away, down and across, in
    /// eighths of a pixel.
    var from = SIMD2<Int8>(0, -1), motion = SIMD4<Int16>.zero
    /// What is between pixels, down and across.
    var filters = SIMD2<UInt8>.zero
    /// Whether it is mixed with what its neighbours would be there, and whether it is bent, and where it is said how.
    var mixes = false, bend: Int32 = -1
    /// How two pictures become one: with a wedge, by their difference, evenly, or by how far away they are.
    enum Mix: UInt8, Sendable { case wedge, difference, even, fill, distance }
    var mix = Mix.even, hasMask = false, isEven = true
    /// How it is filled too: 0 is not at all. Then one of 4 ways.
    var fill: UInt8 = 0, wedge: UInt8 = 0, isOther = false
    /// How much its edges are softened: those that stand and those that lie, and those of both colours.
    var strengths = SIMD4<UInt8>.zero

    var wide: Int { 1 &<< Int(logs.x) }
    var high: Int { 1 &<< Int(logs.y) }
    /// What numbers `mode` has for how a block moves, first for one picture and then for two.
    enum Way { static let nearest: UInt8 = 13, near: UInt8 = 14, global: UInt8 = 15, new: UInt8 = 16, bothNearest: UInt8 = 17, bothGlobal: UInt8 = 23, bothNew: UInt8 = 24 }
    /// Whether its motion was written, at least one.
    @inline(__always) var isNew: Bool { 1 &<< UInt32(mode) & 0x179_0000 as UInt32 != 0 }
    @inline(__always) var isGlobal: Bool { mode == Way.global || mode == Way.bothGlobal }
}

/// How a part of a plane is repaired.
struct AV1Repair: Sendable {
    /// 0 is not at all, 1 with a filter of its own, 2 by smoothing.
    var kind: UInt8 = 0
    /// How strongly it is smoothed.
    var set: UInt8 = 0
    /// Three numbers of the filter down and then three across, or how much of both smoothed ones is in it.
    var factors = SIMD8<Int32>.zero
}

/// Reads one picture after the other. It keeps its room.
struct AV1Reader: ~Copyable {
    typealias V = SIMD2<Int16>
    /// What there is of one row of the largest blocks in one tile.
    struct Part: Sendable { var blocks = 0..<0, numbers = 0 }

    /// All blocks, and where each four by four pixels find theirs.
    private(set) var blocks: [AV1Block] = [], map: [Int32] = []
    /// How large the transforms of brightness are, for each four by four pixels: the power of 2 across, and 8 times that down, from 4 pixels on.
    private(set) var sizes: [UInt8] = []
    /// For each transform there is first how many numbers follow, and from bit 16 on of which kind it is. Then each has its place in the lowest ten bits.
    private(set) var numbers = [UInt32](repeating: 0, count: 1 << 16)
    /// Up to 24 colours for each block that has few: 8 for each plane. After the second number of each block, which ones its pixels have.
    private(set) var palettes: [UInt16] = [], indices: [UInt8] = [], places: [SIMD2<Int32>] = []
    private(set) var bends: [Bend] = []
    /// How each 64 by 64 pixels are cleaned, or -1.
    private(set) var cleaning: [Int8] = [], cleaningStride = 0
    /// How parts of the planes are repaired, and for each plane how many there are across and down, and where its first one is.
    private(set) var repairs: [AV1Repair] = [], repairCounts = InlineArray<3, SIMD3<Int>>(repeating: .zero)
    /// Rows of the largest blocks, tile by tile.
    private(set) var parts: [Part] = []

    private var look = AV1Look(), film = AV1Film(), across = 0, down = 0, filled = 0
    private var moves: [Travel] = [], marks: [UInt8] = [], oldMarks: [UInt8] = []
    /// How others moved here, if they came by: in which direction, and how much later than what it came from.
    private var field: [SIMD4<Int16>] = []
    // The tile.
    private var tileX = 0..<0, tileY = 0..<0
    /// Of those above and at the left: how much their numbers are, and from bit 6 on which sign the first one has. Three planes, one after the other.
    private var someAbove: [UInt8] = [], someLeft = InlineArray<96, UInt8>(repeating: 0), room = 0
    private var guessedAbove: [Bool] = [], guessedLeft = InlineArray<32, Bool>(repeating: false)
    private var quality = 0, strengths = SIMD4<Int8>.zero, readsChanges = false
    private var lastFilters = InlineArray<3, SIMD8<Int32>>(repeating: .zero), lastGuides = InlineArray<3, SIMD2<Int32>>(repeating: .zero)
    // What is known of the block that is just being read.
    private var kinds = InlineArray<1024, UInt8>(repeating: 0), levels = InlineArray<1312, UInt8>(repeating: 0)
    private var steps = InlineArray<3, SIMD2<Int32>>(repeating: .zero)
    // Where a block could come from.
    private var found = InlineArray<8, SIMD4<Int16>>(repeating: .zero), weights = InlineArray<8, Int32>(repeating: 0), count = 0
    private var global = SIMD4<Int16>.zero, matches = 0, news = 0, newSet = 0, nearSet = 0, stillSet = 0
    /// How far each picture is away, those it can be made from. Later ones are negative.
    private var distances = SIMD8<Int32>.zero, isOtherSize: UInt8 = 0
    private var matrices: [UInt8] = [], matrixLevels = SIMD3<UInt8>(repeating: 15), matrixStarts = InlineArray<48, Int>(repeating: 0)
    private let scans = AV1Scans(), sizeOf: InlineArray<36, UInt8> = [0, 2, 17, 0, 0, 0, 1, 3, 5, 19, 0, 0, 16, 4, 6, 8, 21, 0, 0, 18, 7, 9, 11, 0, 0, 0, 20, 10, 12, 14, 0, 0, 0, 0, 13, 15]

    init() {}

    // MARK: - Pictures

    /// Reads a picture, and returns what those need that follow. The bands of earlier ones must be there.
    mutating func read(_ j: AV1Job) -> Band {
        look = j.look; film = j.film; across = look.across; down = look.down; filled = 0
        for i in 0..<8 { distances[i] = Int32(film.distance(look.order, Int(look.orders[i]))) }
        isOtherSize = 0
        for (i, f) in j.others.enumerated() where f.layout.width != look.width || f.layout.height != look.height { isOtherSize |= 2 << UInt8(i) }
        blocks.removeAll(keepingCapacity: true); palettes.removeAll(keepingCapacity: true); indices.removeAll(keepingCapacity: true); places.removeAll(keepingCapacity: true)
        bends.removeAll(keepingCapacity: true); parts.removeAll(keepingCapacity: true)
        map = [Int32](repeating: -1, count: across * down)
        if sizes.count != across * down { sizes = [UInt8](repeating: 0, count: across * down) }
        moves = film.hasFields && !look.isAlone ? [Travel](repeating: Travel(), count: across * down / 4) : []
        oldMarks = j.map?.band(0).marks ?? []
        marks = look.hasSegments && look.readsMap ? [UInt8](repeating: 0, count: across * down) : []
        cleaningStride = ((across + 31) >> 5) * 2; cleaning = [Int8](repeating: -1, count: cleaningStride * ((down + 31) >> 5) * 2)
        room = across + 32; someAbove = [UInt8](repeating: 0, count: 3 * room); guessedAbove = [Bool](repeating: false, count: room)
        prepareRepairs(); prepareMatrices()
        readField(j)
        let before: [UInt16]
        if let o = j.odds { before = o.band(0).wide } else { before = AV1Odds.all + AV1Odds.numbers[look.quality <= 20 ? 0 : look.quality <= 60 ? 1 : look.quality <= 120 ? 2 : 3] }
        var odds = AV1Bits.Odds(repeating: 0)
        for i in 0..<min(before.count, AV1Odds.count) { odds[i] = before[i] }
        var after = before
        let d = j.data.span.bytes, columns = look.columns.count - 1
        for (i, r) in j.tiles.enumerated() {
            var b = AV1Bits(d.extracting(r), odds, adapts: look.adapts)
            readTile(i % columns, i / columns, &b)
            if i == look.teacher, !look.keepsOdds { after = AV1Bits.rested(b.odds) }
        }
        if look.hasSegments, !look.readsMap { marks = oldMarks }
        let made = Band(wide: after, marks: marks, moves: moves)
        moves = []; marks = []; oldMarks = []; field = []
        return made
    }
    private mutating func prepareRepairs() {
        repairs.removeAll(keepingCapacity: true)
        for p in 0..<3 {
            repairCounts[p] = .zero
            if look.repairs[p] == 0 { continue }
            let half = p > 0 ? 1 : 0, log = p > 0 ? look.repairSizes.y : look.repairSizes.x
            func count(_ n: Int) -> Int { max(((n + half) >> half + (1 << log) >> 1) >> log, 1) }
            repairCounts[p] = SIMD3(count(look.fullWidth), count(look.height), repairs.count)
            repairs += [AV1Repair](repeating: AV1Repair(), count: count(look.fullWidth) * count(look.height))
        }
    }
    private mutating func prepareMatrices() {
        if look.matrices == matrixLevels { return }
        matrixLevels = look.matrices
        matrices.removeAll(keepingCapacity: true)
        for p in 0..<3 where look.matrices[p] < 15 {
            for w in 0..<4 { for h in 0..<4 where abs(w - h) < 3 {
                matrixStarts[p * 16 + h * 4 + w] = matrices.count
                matrices += AV1Matrices.matrix(Int(look.matrices[p]), isColor: p > 0, w + 2, h + 2)
            } }
        }
    }
    /// Follows the motion of earlier pictures to where it is now.
    private mutating func readField(_ j: AV1Job) {
        field = []
        if !look.hasFields { return }
        let w = across / 2, h = down / 2
        field = [SIMD4<Int16>](repeating: .zero, count: w * h)
        for f in j.fields {
            let old = f.frame.band(0).moves, order = Int(look.orders[f.from]), toNow = film.distance(order, look.order), sign = f.isEarlier ? -1 : 1
            guard abs(toNow) <= 31, old.count == w * h else { continue }
            var offsets = SIMD8<Int32>.zero
            for i in 1..<8 { offsets[i] = Int32(film.distance(order, Int(f.orders[i]))) }
            for y in 0..<h { for x in 0..<w {
                let m = old[y * w + x], from = Int(m.from.x)
                if from == 0 { continue }
                let offset = Int(offsets[from])
                if offset <= 0 || offset > 31 { continue }
                let v = V(m.motion.x, m.motion.y), p = Self.scaled(v, toNow * sign, offset)
                /// Where it is now, in units of 8 pixels, if that isn't too far away.
                func place(_ at: Int, _ delta: Int, _ most: Int, _ away: Int) -> Int? {
                    let base = at & ~7, to = at + sign * (delta >= 0 ? delta >> 6 : -(-delta >> 6))
                    return to < 0 || to >= most || to < base - away || to >= base + 8 + away ? nil : to
                }
                guard let py = place(y, Int(p.x), h, 0), let px = place(x, Int(p.y), w, 8) else { continue }
                field[py * w + px] = SIMD4(v.x, v.y, Int16(offset), 0)
            } }
        }
    }
    /// How far something moves in another time.
    private static func scaled(_ v: V, _ time: Int, _ of: Int) -> V {
        let f = min(max(time, -31), 31) * (16384 / min(of, 31))
        func one(_ v: Int16) -> Int16 { let p = Int(v) * f; return Int16(min(max(p < 0 ? -((-p + 8192) >> 14) : (p + 8192) >> 14, -16383), 16383)) }
        return V(one(v.x), one(v.y))
    }

    // MARK: - Tiles

    @_lifetime(b: copy b)
    private mutating func readTile(_ c: Int, _ r: Int, _ b: inout AV1Bits) {
        tileX = look.columns[c]..<look.columns[c + 1]; tileY = look.rows[r]..<look.rows[r + 1]
        for p in 0..<3 {
            for x in tileX { someAbove[p * room + x >> (p > 0 ? 1 : 0)] = 0 }
            lastFilters[p] = SIMD8(3, -7, 15, 3, -7, 15, 0, 0); lastGuides[p] = SIMD2(-32, 31)
        }
        for x in tileX { guessedAbove[x] = false }
        quality = look.quality; strengths = .zero
        setSteps(0)
        let log = film.isLarge ? 5 : 4, columns = look.columns.count - 1
        for y in stride(from: tileY.lowerBound, to: tileY.upperBound, by: 1 << log) {
            someLeft = InlineArray(repeating: 0); guessedLeft = InlineArray(repeating: false)
            let first = blocks.count, number = filled
            for x in stride(from: tileX.lowerBound, to: tileX.upperBound, by: 1 << log) {
                readsChanges = look.qualityStep >= 0
                readRepairs(x, y, 1 << log, &b)
                cut(x, y, log, &b)
            }
            let i = (y >> log) * columns + c
            while parts.count <= i { parts.append(Part()) }
            parts[i] = Part(blocks: first..<blocks.count, numbers: number)
        }
    }
    /// Reads how those parts are repaired that begin here.
    @_lifetime(b: copy b)
    private mutating func readRepairs(_ x: Int, _ y: Int, _ size: Int, _ b: inout AV1Bits) {
        if look.repairs == .zero { return }
        for p in 0..<(film.isGray ? 1 : 3) where look.repairs[p] != 0 {
            let half = p > 0 ? 1 : 0, log = p > 0 ? look.repairSizes.y : look.repairSizes.x, n = repairCounts[p]
            func down(_ v: Int) -> Int { (v * 4 >> half + 1 << log - 1) >> log }
            func over(_ v: Int) -> Int { let f = (4 >> half) * look.stretch, d = 8 << log; return (v * f + d - 1) / d }
            for r in down(y)..<max(min(n.y, down(y + size)), down(y)) { for c in over(x)..<max(min(n.x, over(x + size)), over(x)) { repairs[n.z + r * n.x + c] = readRepair(p, &b) } }
        }
    }
    @_lifetime(b: copy b)
    private mutating func readRepair(_ p: Int, _ b: inout AV1Bits) -> AV1Repair {
        var u = AV1Repair()
        switch look.repairs[p] {
        case 1: u.kind = b.flag(AV1Odds.hasWiener) ? 1 : 0
        case 2: u.kind = b.flag(AV1Odds.hasGuided) ? 2 : 0
        default: u.kind = UInt8(b.few(AV1Odds.repair, 3))
        }
        /// A number that is likely near the last one.
        func near(_ low: Int, _ high: Int, _ k: Int, _ last: Int32, _ b: inout AV1Bits) -> Int32 {
            let n = high + 1 - low, r = Int(last) - low
            var i = 0, start = 0, v = 0
            while true {
                let bits = i > 0 ? k + i - 1 : k, a = 1 << bits
                if n <= start + 3 * a { v = b.below(n - start) + start; break }
                if b.half() == 0 { v = b.number(bits) + start; break }
                i += 1; start += a
            }
            func away(_ v: Int, _ r: Int) -> Int { v > 2 * r ? v : v & 1 == 1 ? r - (v + 1) >> 1 : r + v >> 1 }
            return Int32((2 * r <= n ? away(v, r) : n - 1 - away(v, n - 1 - r)) + low)
        }
        if u.kind == 1 {
            var f = lastFilters[p]
            for pass in 0..<2 {
                // Colours have one number less.
                if p == 0 { f[pass * 3] = near(-5, 10, 1, f[pass * 3], &b) }
                f[pass * 3 + 1] = near(-23, 8, 2, f[pass * 3 + 1], &b)
                f[pass * 3 + 2] = near(-17, 46, 3, f[pass * 3 + 2], &b)
            }
            lastFilters[p] = f
            if p > 0 { f[0] = 0; f[3] = 0 }
            u.factors = f
        } else if u.kind == 2 {
            u.set = UInt8(b.number(4))
            var f = lastGuides[p]
            f.x = u.set == 10 || u.set == 11 || u.set == 12 || u.set == 13 ? 0 : near(-96, 31, 4, f.x, &b)
            f.y = u.set >= 14 ? min(max(128 - f.x, -32), 95) : near(-32, 95, 4, f.y, &b)
            lastGuides[p] = f
            u.factors.lowHalf.lowHalf = f
        }
        return u
    }

    // MARK: - Blocks

    /// Reads a square, which can be cut into smaller ones.
    @_lifetime(b: copy b)
    private mutating func cut(_ x: Int, _ y: Int, _ log: Int, _ b: inout AV1Bits) {
        if x >= across || y >= down { return }
        let half = (1 << log) >> 1, quarter = half >> 1, fitsDown = y + half < down, fitsAcross = x + half < across
        var way = 0
        if log > 0 {
            let above = y > tileY.lowerBound && Int(blocks[Int(map[(y - 1) * across + x])].logs.x) < log, left = x > tileX.lowerBound && Int(blocks[Int(map[y * across + x - 1])].logs.y) < log
            let at = AV1Odds.partition + ((log - 1) * 4 + (left ? 2 : 0) + (above ? 1 : 0)) * 16
            if fitsDown, fitsAcross { way = b.many(at, log == 1 ? 4 : log == 5 ? 8 : 10, 16) } else if fitsDown || fitsAcross {
                // How likely it is that it is cut the other way too: a bit for each way that does that.
                let ways: UInt32 = (fitsAcross ? 0b10_1101_1100 : 0b01_0111_1010) & (log == 1 ? 15 : log == 5 ? 255 : 1023)
                var sum: UInt64 = 0
                for k in 1..<10 where ways >> UInt32(k) & 1 == 1 { sum += UInt64(b.odds[at + k - 1] &- b.odds[at + k]) }
                way = b.flag(odds: sum) ? 3 : fitsAcross ? 1 : 2
            } else { way = 3 }
        }
        let n = log
        switch way {
        case 0: block(x, y, n, n, &b)
        case 1: block(x, y, n, n - 1, &b); if fitsDown { block(x, y + half, n, n - 1, &b) }
        case 2: block(x, y, n - 1, n, &b); if fitsAcross { block(x + half, y, n - 1, n, &b) }
        case 3:
            if log == 1 { for k in 0..<4 { block(x + k & 1, y + k >> 1, 0, 0, &b) } } else { for k in 0..<4 { cut(x + (k & 1) * half, y + (k >> 1) * half, log - 1, &b) } }
        case 4: block(x, y, n - 1, n - 1, &b); block(x + half, y, n - 1, n - 1, &b); block(x, y + half, n, n - 1, &b)
        case 5: block(x, y, n, n - 1, &b); block(x, y + half, n - 1, n - 1, &b); block(x + half, y + half, n - 1, n - 1, &b)
        case 6: block(x, y, n - 1, n - 1, &b); block(x, y + half, n - 1, n - 1, &b); block(x + half, y, n - 1, n, &b)
        case 7: block(x, y, n - 1, n, &b); block(x + half, y, n - 1, n - 1, &b); block(x + half, y + half, n - 1, n - 1, &b)
        case 8: for k in 0..<4 where y + k * quarter < down { block(x, y + k * quarter, n, n - 2, &b) }
        default: for k in 0..<4 where x + k * quarter < across { block(x + k * quarter, y, n - 2, n, &b) }
        }
    }
    /// The block of a place that was already read.
    @inline(__always) private mutating func block(at x: Int, _ y: Int) -> AV1Block { blocks[Int(map[y &* across &+ x])] }

    @_lifetime(b: copy b)
    private mutating func block(_ x: Int, _ y: Int, _ logWide: Int, _ logHigh: Int, _ b: inout AV1Bits) {
        var o = AV1Block()
        o.x = UInt16(x); o.y = UInt16(y); o.logs = SIMD2(UInt8(logWide), UInt8(logHigh)); o.size = sizeOf[logHigh * 6 + logWide]
        let wide = 1 << logWide, high = 1 << logHigh, cols = min(wide, across - x), rows = min(high, down - y)
        o.hasColor = !film.isGray && (high > 1 || y & 1 == 1) && (wide > 1 || x & 1 == 1)
        o.hasUp = y > tileY.lowerBound; o.hasLeft = x > tileX.lowerBound
        if o.hasColor { o.hasColorUp = high == 1 ? y - 2 >= tileY.lowerBound : o.hasUp; o.hasColorLeft = wide == 1 ? x - 2 >= tileX.lowerBound : o.hasLeft }
        // What isn't there is like a block that is filled with an average.
        let up = o.hasUp ? block(at: x, y - 1) : AV1Block(), side = o.hasLeft ? block(at: x - 1, y) : AV1Block()
        if look.isAlone { readAlone(&o, up, side, cols, rows, &b) } else { readAmong(&o, up, side, cols, rows, &b) }
        if o.palettes != .zero { readIndices(o, cols, rows, &b) }
        readSizes(&o, up, side, &b)
        o.strengths = strengths(o)
        // Those that follow can ask for it.
        let n = Int32(truncatingIfNeeded: blocks.count)
        do {
            var m = map.mutableSpan
            for r in y..<y &+ rows { let at = r &* across; for i in at &+ x..<at &+ x &+ cols { m[i] = n } }
        }
        if !marks.isEmpty { for r in y..<y + rows { for c in x..<x + cols { marks[r * across + c] = o.segment } } }
        if !moves.isEmpty { keepMotion(o, cols, rows) }
        if o.isEmpty { clear(o) } else { readNumbers(&o, cols, rows, &b) }
        blocks.append(o)
    }
    /// Keeps how a block moved for pictures that come later: only what comes from earlier ones, and not from too far away.
    private mutating func keepMotion(_ o: AV1Block, _ cols: Int, _ rows: Int) {
        var t = Travel()
        for k in 0..<2 where o.from[k] > 0 && distances[Int(o.from[k])] > 0 {
            let v = V(o.motion[2 * k], o.motion[2 * k + 1])
            if abs(Int(v.x)) <= 4095, abs(Int(v.y)) <= 4095 { t.motion = SIMD4(v.x, v.y, 0, 0); t.from.x = UInt8(o.from[k]) }
        }
        if t.from.x == 0 { return }
        let x = Int(o.x), y = Int(o.y), w = across / 2
        // Of small blocks the last one counts.
        for r in y >> 1..<(y + rows) >> 1 { for c in x >> 1..<(x + cols) >> 1 { moves[r * w + c] = t } }
    }

    // MARK: - What all blocks have

    @_lifetime(b: copy b)
    private mutating func readAlone(_ o: inout AV1Block, _ up: AV1Block, _ side: AV1Block, _ cols: Int, _ rows: Int, _ b: inout AV1Bits) {
        if look.readsSegmentFirst { readSegment(&o, up, side, &b) }
        readEmpty(&o, up, side, &b)
        if !look.readsSegmentFirst { readSegment(&o, up, side, &b) }
        o.isLossless = look.lossless >> o.segment & 1 == 1
        readChanges(o, &b)
        if look.hasCopies, b.flag(AV1Odds.copies) {
            o.isMoved = true; o.isCopy = true; o.filters = SIMD2(3, 3)
            findMotion(o, isBoth: false)
            var v = V(found[0].x, found[0].y)
            if v == .zero { v = V(found[1].x, found[1].y) }
            if v == .zero {
                let size = film.isLarge ? 32 : 16
                v = Int(o.y) - size < tileY.lowerBound ? V(0, Int16(-(size * 4 + 256) * 8)) : V(Int16(-(size * 32)), 0)
            }
            v = readMotion(v, 1, &b)
            // It can only be a copy of what is already there. Anything else is damage.
            o.motion = SIMD4(v.x & ~7, v.y & ~7, 0, 0)
            return
        }
        let near = SIMD16<UInt8>(0, 1, 2, 3, 4, 4, 4, 4, 3, 0, 1, 2, 0, 0, 0, 0)
        o.mode = UInt8(b.many(AV1Odds.mode + (Int(near[Int(up.isMoved ? 0 : up.mode)]) * 5 + Int(near[Int(side.isMoved ? 0 : side.mode)])) * 16, 13, 16))
        readFill(&o, up, side, &b)
    }
    @_lifetime(b: copy b)
    private mutating func readAmong(_ o: inout AV1Block, _ up: AV1Block, _ side: AV1Block, _ cols: Int, _ rows: Int, _ b: inout AV1Bits) {
        let x = Int(o.x), y = Int(o.y)
        if look.hasSegments {
            /// The lowest one that was there before.
            func old() -> UInt8 {
                if oldMarks.isEmpty { return 0 }
                var m: UInt8 = 7
                for r in y..<y + rows { for c in x..<x + cols { m = min(m, oldMarks[r * across + c]) } }
                return m
            }
            func remember(_ v: Bool) { for i in 0..<cols { guessedAbove[x + i] = v }; for i in 0..<rows { guessedLeft[(y + i) & 31] = v } }
            func choose(_ b: inout AV1Bits) {
                if look.guessesMap {
                    let isGuessed = b.flag(AV1Odds.segmentIsGuessed + ((guessedLeft[y & 31] ? 1 : 0) + (guessedAbove[x] ? 1 : 0)) * 2)
                    if isGuessed { o.segment = old() } else { readSegment(&o, up, side, &b) }
                    remember(isGuessed)
                } else { readSegment(&o, up, side, &b) }
            }
            if !look.readsMap { o.segment = old() } else if look.readsSegmentFirst { choose(&b) }
            readFirst(&b)
            if look.readsMap, !look.readsSegmentFirst { if o.isEmpty { remember(false); readSegment(&o, up, side, &b) } else { choose(&b) } }
        } else { readFirst(&b) }
        func readFirst(_ b: inout AV1Bits) {
            let s = look.segments[Int(o.segment)]
            if look.both != nil, s.has & 0xE0 == 0, o.logs.x > 0, o.logs.y > 0 { o.skipsAll = b.flag(AV1Odds.skipMode + ((up.skipsAll ? 1 : 0) + (side.skipsAll ? 1 : 0)) * 2) }
            if o.skipsAll { o.isEmpty = true } else { readEmpty(&o, up, side, &b) }
        }
        o.isLossless = look.lossless >> o.segment & 1 == 1
        readChanges(o, &b)
        let s = look.segments[Int(o.segment)]
        if o.skipsAll { o.isMoved = true } else if s.has(AV1Look.Segment.from) { o.isMoved = s.values[AV1Look.Segment.from] != 0 } else if s.has(AV1Look.Segment.isGlobal) { o.isMoved = true } else {
            let a = up.from.x <= 0, l = side.from.x <= 0
            o.isMoved = b.flag(AV1Odds.moves + (o.hasUp && o.hasLeft ? a && l ? 3 : a || l ? 1 : 0 : o.hasUp || o.hasLeft ? (o.hasUp ? a : l) ? 2 : 0 : 0) * 2)
        }
        if o.isMoved { readMoved(&o, up, side, &b) } else {
            o.mode = UInt8(b.many(AV1Odds.modeAmong + min(min(Int(o.logs.x), Int(o.logs.y)), 3) * 16, 13, 16))
            readFill(&o, up, side, &b)
        }
    }
    @_lifetime(b: copy b)
    private mutating func readSegment(_ o: inout AV1Block, _ up: AV1Block, _ side: AV1Block, _ b: inout AV1Bits) {
        if !look.hasSegments { return }
        let u = o.hasUp ? Int(up.segment) : -1, l = o.hasLeft ? Int(side.segment) : -1, c = o.hasUp && o.hasLeft ? Int(block(at: Int(o.x) - 1, Int(o.y) - 1).segment) : -1
        let guess = u < 0 ? max(l, 0) : l < 0 ? u : c == u ? u : l
        if o.isEmpty { o.segment = UInt8(guess); return }
        let set = c < 0 ? 0 : c == u && c == l ? 2 : c == u || c == l || u == l ? 1 : 0, d = b.many(AV1Odds.segment + set * 8, 8, 8), n = look.lastSegment + 1
        var v = d
        if guess > 0 {
            if guess >= n - 1 { v = n - d - 1 } else {
                let isLow = 2 * guess < n, reach = isLow ? 2 * guess : 2 * (n - guess - 1)
                v = d <= reach ? d & 1 == 1 ? guess + (d + 1) >> 1 : guess - d >> 1 : isLow ? d : n - (d + 1)
            }
        }
        o.segment = UInt8(min(max(v, 0), look.lastSegment))
    }
    @_lifetime(b: copy b)
    private mutating func readEmpty(_ o: inout AV1Block, _ up: AV1Block, _ side: AV1Block, _ b: inout AV1Bits) {
        o.isEmpty = look.readsSegmentFirst && look.segments[Int(o.segment)].has(AV1Look.Segment.isEmpty) || b.flag(AV1Odds.skip + ((up.isEmpty ? 1 : 0) + (side.isEmpty ? 1 : 0)) * 2)
    }
    /// How 64 by 64 pixels are cleaned, and how much finer or coarser numbers are from here on.
    @_lifetime(b: copy b)
    private mutating func readChanges(_ o: AV1Block, _ b: inout AV1Bits) {
        if look.cleans, !o.isEmpty {
            let c = Int(o.x) >> 4, r = Int(o.y) >> 4
            if cleaning[r * cleaningStride + c] < 0 {
                let v = Int8(b.number(look.cleanBits))
                for i in r..<r + max(o.high >> 4, 1) { for k in c..<c + max(o.wide >> 4, 1) { cleaning[i * cleaningStride + k] = v } }
            }
        }
        let largest: UInt8 = film.isLarge ? 5 : 4
        if !readsChanges { return }
        readsChanges = false
        if o.logs == SIMD2(largest, largest), o.isEmpty { return }
        func change(_ i: Int, _ b: inout AV1Bits) -> Int {
            var v = b.few(i, 4)
            if v == 3 { let n = b.number(3) + 1; v = b.number(n) + 1 << n + 1 }
            return v > 0 && b.half() == 1 ? -v : v
        }
        let d = change(AV1Odds.quality, &b)
        if d != 0 { quality = min(max(quality + d << look.qualityStep, 1), 255) }
        if look.strengthStep >= 0 {
            for i in 0..<(look.hasStrengths ? film.isGray ? 2 : 4 : 1) {
                let d = change(AV1Odds.strength + (look.hasStrengths ? i + 1 : 0) * 4, &b)
                strengths[i] = Int8(min(max(Int(strengths[i]) + d << look.strengthStep, -63), 63))
            }
        }
    }
    /// How coarse the numbers of a segment are.
    private mutating func setSteps(_ segment: Int) {
        let q = look.quality(segment, look.qualityStep >= 0 ? quality : look.quality), at = (film.bits - 8) / 2 * 256
        func index(_ d: Int) -> Int { at + min(max(q + d, 0), 255) }
        steps[0] = SIMD2(AV1Tables.firstSteps[index(look.firstChange)], AV1Tables.steps[index(0)])
        steps[1] = SIMD2(AV1Tables.firstSteps[index(look.colorFirst.x)], AV1Tables.steps[index(look.colorOther.x)])
        steps[2] = SIMD2(AV1Tables.firstSteps[index(look.colorFirst.y)], AV1Tables.steps[index(look.colorOther.y)])
    }
    /// How much the edges of a block are softened.
    private mutating func strengths(_ o: AV1Block) -> SIMD4<UInt8> {
        var all = SIMD4<UInt8>.zero
        if look.strengths.x == 0, look.strengths.y == 0 { return all }
        let s = look.segments[Int(o.segment)]
        for i in 0..<4 {
            var v = min(max(Int(look.strengths[i]) + (look.strengthStep >= 0 ? Int(strengths[look.hasStrengths ? i : 0]) : 0), 0), 63)
            if s.has(AV1Look.Segment.strength + i) { v = min(max(v + Int(s.values[AV1Look.Segment.strength + i]), 0), 63) }
            if look.changesStrength {
                let from = Int(max(o.from.x, 0)), up = v >> 5
                v += Int(look.forPictures[from]) << up
                if from > 0 { v += Int(o.isGlobal ? look.forModes.x : look.forModes.y) << up }
                v = min(max(v, 0), 63)
            }
            all[i] = UInt8(v)
        }
        return all
    }

    // MARK: - Filled blocks

    /// Reads all about how a block is filled that comes after its mode.
    @_lifetime(b: copy b)
    private mutating func readFill(_ o: inout AV1Block, _ up: AV1Block, _ side: AV1Block, _ b: inout AV1Bits) {
        let hasAngles = o.size >= 3, most = max(o.logs.x, o.logs.y)
        func angle(_ m: UInt8, _ b: inout AV1Bits) -> Int8 { hasAngles && m >= 1 && m <= 8 ? Int8(b.many(AV1Odds.angle + (Int(m) - 1) * 8, 7, 8) - 3) : 0 }
        o.angle = angle(o.mode, &b)
        if o.hasColor {
            let canFollow = most <= (o.isLossless ? 1 : 3)
            o.colorMode = UInt8(b.many(AV1Odds.colorMode + ((canFollow ? 13 : 0) + Int(o.mode)) * 16, canFollow ? 14 : 13, 16))
            if o.colorMode == 13 {
                let s = b.many(AV1Odds.colorSigns, 8, 8) + 1, u = s / 3, v = s % 3
                func factor(_ a: Int, _ c: Int, _ b: inout AV1Bits) -> Int8 { if a == 0 { return 0 }; let f = 1 + b.many(AV1Odds.colorFactor + ((a - 1) * 3 + c) * 16, 16, 16); return Int8(a == 1 ? -f : f) }
                o.follows.x = factor(u, v, &b); o.follows.y = factor(v, u, &b)
            }
            o.colorAngle = angle(o.colorMode, &b)
        }
        if look.hasScreenTools, hasAngles, most <= 4 { readPalettes(&o, up, side, &b) }
        if film.hasSmooth, o.mode == 0, o.palettes.x == 0, most <= 3, b.flag(AV1Odds.smooth + Int(o.size) * 2) { o.smooth = UInt8(b.many(AV1Odds.smoothMode, 5, 8) + 1) }
    }
    @_lifetime(b: copy b)
    private mutating func readPalettes(_ o: inout AV1Block, _ up: AV1Block, _ side: AV1Block, _ b: inout AV1Bits) {
        let set = Int(o.logs.x + o.logs.y) - 2, bits = film.bits, start = palettes.count
        /// Reads the colours of a plane. Those of blocks nearby can be there again.
        func colors(_ p: Int, _ n: Int, _ b: inout AV1Bits) {
            var old: [UInt16] = []
            func add(_ k: AV1Block) { if k.palettes[p] > 0 { old += palettes[Int(k.palette) + p * 8..<Int(k.palette) + p * 8 + Int(k.palettes[p])] } }
            if o.y & 15 != 0, o.hasUp { add(up) }
            if o.hasLeft { add(side) }
            old.sort()
            var all: [UInt16] = [], last: UInt16?
            for c in old where c != last && all.count < n { last = c; if b.half() == 1 { all.append(c) } }
            if all.count < n {
                all.append(UInt16(b.number(bits)))
                if all.count < n {
                    var w = bits - 3 + b.number(2)
                    while all.count < n {
                        let v = min(Int(all[all.count - 1]) + b.number(w) + 1 - p, 1 << bits - 1), left = 1 << bits - v - 1 + p
                        all.append(UInt16(v))
                        var most = 0
                        while 1 << most < left { most += 1 }
                        w = min(w, most)
                    }
                }
            }
            all.sort()
            for i in 0..<n { palettes[start + p * 8 + i] = all[i] }
        }
        func begin() { if palettes.count == start { palettes += [UInt16](repeating: 0, count: 24) }; o.palette = Int32(start) }
        if o.mode == 0, b.flag(AV1Odds.hasPalette + (set * 3 + (up.palettes.x > 0 ? 1 : 0) + (side.palettes.x > 0 ? 1 : 0)) * 2) {
            let n = b.many(AV1Odds.paletteSize + set * 8, 7, 8) + 2
            o.palettes.x = UInt8(n)
            begin(); colors(0, n, &b)
        }
        if o.hasColor, o.colorMode == 0, b.flag(AV1Odds.hasColorPalette + (o.palettes.x > 0 ? 2 : 0)) {
            let n = b.many(AV1Odds.paletteSize + (7 + set) * 8, 7, 8) + 2
            o.palettes.y = UInt8(n)
            begin(); colors(1, n, &b)
            let at = start + 16
            if b.half() == 1 {
                let w = bits - 4 + b.number(2)
                var v = b.number(bits)
                palettes[at] = UInt16(v)
                for i in 1..<n {
                    var d = b.number(w)
                    if d > 0, b.half() == 1 { d = -d }
                    v = (v + d) & (1 << bits - 1)
                    palettes[at + i] = UInt16(v)
                }
            } else { for i in 0..<n { palettes[at + i] = UInt16(b.number(bits)) } }
        }
    }
    /// Reads which one of the few colours each pixel has.
    @_lifetime(b: copy b)
    private mutating func readIndices(_ o: AV1Block, _ cols: Int, _ rows: Int, _ b: inout AV1Bits) {
        let entry = Int(o.palette) / 24
        while places.count <= entry { places.append(SIMD2(-1, -1)) }
        for p in 0..<2 where o.palettes[p] > 0 {
            let n = Int(o.palettes[p]), start = indices.count
            var wide = o.wide * 4 >> p, high = o.high * 4 >> p, w = cols * 4 >> p, h = rows * 4 >> p
            if wide < 4 { wide += 2; w += 2 }
            if high < 4 { high += 2; h += 2 }
            places[entry][p] = Int32(start)
            indices += [UInt8](repeating: 0, count: wide * high)
            indices[start] = UInt8(b.below(n))
            let odds = AV1Odds.paletteColor + (p * 7 + n - 2) * 40
            for i in 1..<max(w + h - 1, 1) {
                for c in stride(from: min(i, w - 1), through: max(0, i - h + 1), by: -1) {
                    let at = start + (i - c) * wide + c
                    // Colours nearby are likely: they come first, those that are there more often before others.
                    var order: SIMD8<UInt8> = [0, 1, 2, 3, 4, 5, 6, 7], scores = SIMD8<UInt8>.zero
                    if c > 0 { scores[Int(indices[at - 1])] += 2 }
                    if c > 0, i > c { scores[Int(indices[at - wide - 1])] += 1 }
                    if i > c { scores[Int(indices[at - wide])] += 2 }
                    for k in 0..<3 {
                        var best = k
                        for m in k + 1..<max(n, k + 1) where scores[m] > scores[best] { best = m }
                        let s = scores[best], v = order[best]
                        while best > k { scores[best] = scores[best - 1]; order[best] = order[best - 1]; best -= 1 }
                        scores[k] = s; order[k] = v
                    }
                    let set: InlineArray<9, Int> = [0, 0, 0, 0, 0, 4, 3, 2, 1]
                    let v = b.many(odds + set[Int(scores[0] + 2 * scores[1] + 2 * scores[2])] * 8, n, 8)
                    indices[at] = order[v]
                }
            }
            // What is outside of the picture is like its edge.
            for r in 0..<h { for c in w..<max(wide, w) { indices[start + r * wide + c] = indices[start + r * wide + w - 1] } }
            for r in h..<max(high, h) { for c in 0..<wide { indices[start + r * wide + c] = indices[start + (h - 1) * wide + c] } }
        }
    }

    // MARK: - Moved blocks

    @_lifetime(b: copy b)
    private mutating func readMoved(_ o: inout AV1Block, _ up: AV1Block, _ side: AV1Block, _ b: inout AV1Bits) {
        typealias Way = AV1Block.Way
        let s = look.segments[Int(o.segment)], isLarge = o.logs.x > 0 && o.logs.y > 0
        readSources(&o, up, side, s, &b)
        let isBoth = o.from.y > 0
        findMotion(o, isBoth: isBoth)
        // How it moves.
        if o.skipsAll { o.mode = Way.bothNearest } else if s.has(AV1Look.Segment.isEmpty) || s.has(AV1Look.Segment.isGlobal) { o.mode = Way.global } else if isBoth {
            let sets: InlineArray<15, Int> = [0, 1, 1, 1, 1, 1, 2, 3, 4, 4, 4, 4, 5, 6, 7]
            o.mode = Way.bothNearest + UInt8(b.many(AV1Odds.bothMode + sets[(nearSet >> 1) * 5 + min(newSet, 4)] * 8, 8, 8))
        } else {
            o.mode = !b.flag(AV1Odds.isNew + newSet * 2) ? Way.new : !b.flag(AV1Odds.isNotGlobal + stillSet * 2) ? Way.global : !b.flag(AV1Odds.isNear + nearSet * 2) ? Way.nearest : Way.near
        }
        // Which one of those that were found.
        var which = 0
        let hasNear = 1 << UInt32(o.mode) & 0x64_4000 as UInt32 != 0, first = hasNear ? 1 : 0
        if hasNear || o.mode == Way.new || o.mode == Way.bothNew {
            which = first
            for i in first..<first + 2 where count > i + 1 {
                let set = weights[i] >= 640 ? weights[i + 1] < 640 ? 1 : 0 : 2
                if !b.flag(AV1Odds.isFarther + set * 2) { which = i; break }
                which = i + 1
            }
        }
        /// What each of both does: 0 nearest, 1 near, 2 as everything, 3 its own way.
        let ways: InlineArray<12, SIMD2<UInt8>> = [SIMD2(0, 0), SIMD2(1, 1), SIMD2(2, 2), SIMD2(3, 3), SIMD2(0, 0), SIMD2(1, 1), SIMD2(0, 3), SIMD2(3, 0), SIMD2(1, 3), SIMD2(3, 1), SIMD2(2, 2), SIMD2(3, 3)]
        let way = ways[Int(o.mode) - 13]
        for k in 0..<(isBoth ? 2 : 1) {
            var v = V(global[2 * k], global[2 * k + 1])
            if way[k] != 2 { let f = found[way[k] == 0 || way[k] == 3 && count <= 1 ? 0 : which]; v = V(f[2 * k], f[2 * k + 1]) }
            if way[k] == 3 { v = readMotion(v, 0, &b) }
            o.motion[2 * k] = v.x; o.motion[2 * k + 1] = v.y
        }
        // Filled too, mixed with its neighbours, or bent.
        let group = min(min(Int(o.logs.x), Int(o.logs.y)), 3) - 1
        if !o.skipsAll, film.hasFilledToo, !isBoth, o.size >= 3, o.size <= 9, b.flag(AV1Odds.isFilledToo + group * 2) {
            o.fill = UInt8(b.few(AV1Odds.fillMode + group * 4, 4) + 1)
            o.from.y = 0
            o.mix = .fill
            if b.flag(AV1Odds.fillHasWedge + Int(o.size) * 2) { o.mix = .wedge; o.wedge = UInt8(b.many(AV1Odds.wedge + Int(o.size) * 16, 16, 16)) }
        }
        let bend = look.bend[Int(o.from.x)].kind.rawValue
        if !o.skipsAll, look.bends, isLarge, look.isWholeMotion || !o.isGlobal || bend < 2, !isBoth, o.fill == 0, hasMovedNeighbor(o) {
            let samples = findSamples(o)
            if look.isWholeMotion || samples.count == 0 || !look.hasBent || isOtherSize >> UInt8(o.from.x) & 1 == 1 { o.mixes = b.flag(AV1Odds.mixes + Int(o.size) * 2) } else {
                let v = b.few(AV1Odds.bend + Int(o.size) * 4, 3)
                o.mixes = v == 1
                if v == 2 { o.bend = -2; if let m = samples.bend(o) { o.bend = Int32(bends.count); bends.append(m) } }
            }
        }
        // How two become one.
        if isBoth, !o.skipsAll {
            func near(_ k: AV1Block, _ isThere: Bool, _ v: Bool, _ last: Int) -> Int { !isThere ? 0 : k.from.y > 0 ? v ? 1 : 0 : k.from.x == 7 ? last : 0 }
            if film.hasMasks { o.hasMask = b.flag(AV1Odds.hasMask + min(near(up, o.hasUp, up.hasMask, 3) + near(side, o.hasLeft, side.hasMask, 3), 5) * 2) }
            if !o.hasMask {
                if film.weighsDistance {
                    let isMiddle = abs(distances[Int(o.from.x)]) == abs(distances[Int(o.from.y)])
                    o.isEven = b.flag(AV1Odds.isEven + ((isMiddle ? 3 : 0) + near(up, o.hasUp, up.isEven, 1) + near(side, o.hasLeft, side.isEven, 1)) * 2)
                    if !o.isEven { o.mix = .distance }
                }
            } else {
                let hasWedge = isLarge && max(o.logs.x, o.logs.y) <= 3
                o.mix = hasWedge && !b.flag(AV1Odds.maskKind + Int(o.size) * 2) ? .wedge : .difference
                if o.mix == .wedge { o.wedge = UInt8(b.many(AV1Odds.wedge + Int(o.size) * 16, 16, 16)) }
                o.isOther = b.half() == 1
            }
        }
        // What is between pixels.
        if look.filter == 4 {
            let needs = !o.skipsAll && o.bend == -1 && !(isLarge && o.isGlobal && bend != 1 && !(isBoth && look.bend[Int(o.from.y)].kind == .moved))
            for d in 0..<(film.hasTwoFilters ? 2 : 1) where needs {
                func near(_ k: AV1Block, _ isThere: Bool) -> Int { isThere && (k.from.x == o.from.x || k.from.y == o.from.x) ? Int(k.filters[d]) : 3 }
                let l = near(side, o.hasLeft), a = near(up, o.hasUp)
                o.filters[d] = UInt8(b.few(AV1Odds.filter + ((d * 2 + (isBoth ? 1 : 0)) * 4 + (l == a ? l : l == 3 ? a : a == 3 ? l : 3)) * 4, 3))
            }
            if !film.hasTwoFilters { o.filters.y = o.filters.x }
        } else { o.filters = SIMD2(repeating: UInt8(look.filter)) }
    }
    /// Reads which pictures a block comes from.
    @_lifetime(b: copy b)
    private mutating func readSources(_ o: inout AV1Block, _ up: AV1Block, _ side: AV1Block, _ s: AV1Look.Segment, _ b: inout AV1Bits) {
        if o.skipsAll { o.from = look.both!; return }
        if s.has(AV1Look.Segment.from) { o.from = SIMD2(Int8(s.values[AV1Look.Segment.from]), -1); return }
        if s.has(AV1Look.Segment.isEmpty) || s.has(AV1Look.Segment.isGlobal) { o.from = SIMD2(1, -1); return }
        // How often those nearby came from each.
        var n = SIMD8<UInt8>.zero
        let all = SIMD4(up.from.x, up.from.y, side.from.x, side.from.y)
        for i in 0..<4 where all[i] > 0 { n[Int(all[i])] += 1 }
        func more(_ a: UInt8, _ c: UInt8) -> Int { a < c ? 0 : a == c ? 1 : 2 }
        let early = n[1] + n[2], middle = n[3] + n[4], late = n[5] + n[6]
        let isIn = more(early + middle, late + n[7]), group = more(early, middle), first = more(n[1], n[2]), second = more(n[3], n[4]), last = more(late, n[7]), later = more(n[5], n[6])
        func isLater(_ f: Int8) -> Bool { f >= 5 }
        let a = up.from.x <= 0, l = side.from.x <= 0, aOne = up.from.y <= 0, lOne = side.from.y <= 0
        var isBoth = false
        if look.canBeBoth, o.logs.x > 0, o.logs.y > 0 {
            var set = 1
            if o.hasUp, o.hasLeft {
                set = aOne && lOne ? (isLater(up.from.x) != isLater(side.from.x) ? 1 : 0) : aOne ? (isLater(up.from.x) || a ? 3 : 2) : lOne ? (isLater(side.from.x) || l ? 3 : 2) : 4
            } else if o.hasUp { set = aOne ? isLater(up.from.x) ? 1 : 0 : 3 } else if o.hasLeft { set = lOne ? isLater(side.from.x) ? 1 : 0 : 3 }
            isBoth = b.flag(AV1Odds.both + set * 2)
        }
        if !isBoth {
            let k = AV1Odds.single
            func ask(_ set: Int, _ i: Int, _ b: inout AV1Bits) -> Bool { b.flag(k + (set * 6 + i) * 2) }
            o.from.x = ask(isIn, 0, &b) ? ask(last, 1, &b) ? 7 : ask(later, 5, &b) ? 6 : 5 : ask(group, 2, &b) ? ask(second, 4, &b) ? 4 : 3 : ask(first, 3, &b) ? 2 : 1
            return
        }
        // Whether both are earlier or both later, which isn't likely.
        let aBoth = o.hasUp && !a && !aOne, lBoth = o.hasLeft && !l && !lOne
        let aSame = aBoth && isLater(up.from.x) == isLater(up.from.y), lSame = lBoth && isLater(side.from.x) == isLater(side.from.y)
        var set = 2
        if o.hasUp, !a, o.hasLeft, !l {
            let same = isLater(up.from.x) == isLater(side.from.x) ? 1 : 0
            if !aBoth, !lBoth { set = 1 + 2 * same } else if !aBoth { set = lSame ? 3 + same : 1 } else if !lBoth { set = aSame ? 3 + same : 1 } else {
                set = !aSame && !lSame ? 0 : !aSame || !lSame ? 2 : 3 + ((up.from.x == 5) == (side.from.x == 5) ? 1 : 0)
            }
        } else if o.hasUp, o.hasLeft { set = aBoth ? aSame ? 3 : 1 : lBoth ? lSame ? 3 : 1 : 2 } else if aBoth { set = aSame ? 4 : 0 } else if lBoth { set = lSame ? 4 : 0 }
        if !b.flag(AV1Odds.sameWay + set * 2) {
            func ask(_ set: Int, _ i: Int, _ b: inout AV1Bits) -> Bool { b.flag(AV1Odds.sameWayFirst + (set * 3 + i) * 2) }
            o.from = ask(isIn, 0, &b) ? SIMD2(5, 7) : ask(more(n[2], middle), 1, &b) ? ask(second, 2, &b) ? SIMD2(1, 4) : SIMD2(1, 3) : SIMD2(1, 2)
            return
        }
        func one(_ set: Int, _ i: Int, _ b: inout AV1Bits) -> Bool { b.flag(AV1Odds.first + (set * 3 + i) * 2) }
        func two(_ set: Int, _ i: Int, _ b: inout AV1Bits) -> Bool { b.flag(AV1Odds.second + (set * 2 + i) * 2) }
        o.from.x = !one(group, 0, &b) ? one(first, 1, &b) ? 2 : 1 : one(second, 2, &b) ? 4 : 3
        o.from.y = !two(last, 0, &b) ? two(later, 1, &b) ? 6 : 5 : 7
    }
    /// Reads how much a motion differs from another one.
    /// - Parameter set: 1 for copies from the same picture.
    @_lifetime(b: copy b)
    private mutating func readMotion(_ from: V, _ set: Int, _ b: inout AV1Bits) -> V {
        func one(_ c: Int, _ b: inout AV1Bits) -> Int {
            let k = set * 2 + c, isNegative = b.flag(AV1Odds.sign + k * 2), size = b.many(AV1Odds.size + k * 16, 11, 16)
            var v = 0, quarters = 3, eighth = 1
            if size == 0 {
                v = b.bit(AV1Odds.firstBit + k * 2)
                if !look.isWholeMotion { quarters = b.few(AV1Odds.firstQuarters + (k * 2 + v) * 4, 4) }
                if look.hasEighths { eighth = b.bit(AV1Odds.firstEighth + k * 2) }
            } else {
                for i in 0..<size { v |= b.bit(AV1Odds.bits + (k * 10 + i) * 2) << i }
                if !look.isWholeMotion { quarters = b.few(AV1Odds.quarters + k * 4, 4) }
                if look.hasEighths { eighth = b.bit(AV1Odds.eighth + k * 2) }
                v += 2 << (size - 1)
            }
            let all = v << 3 + quarters << 1 + eighth + 1
            return isNegative ? -all : all
        }
        let which = b.few(AV1Odds.joint + set * 4, 4)
        var v = from
        if which >= 2 { v.x = Int16(truncatingIfNeeded: min(max(Int(v.x) + one(0, &b), -16383), 16383)) }
        if which & 1 == 1 { v.y = Int16(truncatingIfNeeded: min(max(Int(v.y) + one(1, &b), -16383), 16383)) }
        return v
    }

    // MARK: - Where blocks could come from

    /// Leaves out what is finer than this picture allows.
    @inline(__always) private mutating func rounded(_ v: V) -> V {
        if look.hasEighths { return v }
        func one(_ v: Int16) -> Int16 {
            if look.isWholeMotion { let a = (abs(v) &+ 3) & ~7; return v > 0 ? a : 0 &- a }
            return v & 1 == 0 ? v : v > 0 ? v &- 1 : v &+ 1
        }
        return V(one(v.x), one(v.y))
    }
    /// How the middle of a block moves if it does what the whole picture does.
    private mutating func globalMotion(_ from: Int, _ o: AV1Block) -> V {
        let g = look.bend[from]
        if from <= 0 || g.kind == .none { return .zero }
        if g.kind == .moved { return rounded(V(Int16(truncatingIfNeeded: g.v[0] >> 13), Int16(truncatingIfNeeded: g.v[1] >> 13))) }
        let x = Int(o.x) * 4 + o.wide * 2 - 1, y = Int(o.y) * 4 + o.high * 2 - 1
        let across = (Int(g.v[2]) - 65536) * x + Int(g.v[3]) * y + Int(g.v[0]), down = Int(g.v[4]) * x + (Int(g.v[5]) - 65536) * y + Int(g.v[1])
        func scaled(_ v: Int) -> Int16 {
            let s = look.hasEighths ? 13 : 14, a = (abs(v) + 1 << (s - 1)) >> s
            return Int16(truncatingIfNeeded: (v < 0 ? -a : a) * (look.hasEighths ? 1 : 2))
        }
        return rounded(V(scaled(down), scaled(across)))
    }
    /// Adds a motion, or makes it more likely if it is already there.
    @inline(__always) private mutating func add(_ v: SIMD4<Int16>, _ weight: Int32) {
        var i = 0
        while i < count { if found[i] == v { weights[i] &+= weight; return }; i &+= 1 }
        if count < 8 { found[count] = v; weights[count] = weight; count &+= 1 }
    }
    /// Adds how a block moves, if it comes from the same pictures.
    @inline(__always) private mutating func add(_ i: Int32, _ o: AV1Block, _ isBoth: Bool, _ weight: Int32) {
        let from = blocks[Int(i)].from
        if isBoth {
            if from != o.from { return }
            let k = blocks[Int(i)]
            var v = k.motion
            if k.mode == AV1Block.Way.bothGlobal {
                if look.bend[Int(from.x)].kind.rawValue > 1 { v.lowHalf = global.lowHalf }
                if look.bend[Int(from.y)].kind.rawValue > 1 { v.highHalf = global.highHalf }
            }
            v.lowHalf = rounded(v.lowHalf); v.highHalf = rounded(v.highHalf)
            matches = 1
            add(v, weight)
            if k.isNew { news += 1 }
            return
        }
        for l in 0..<2 where from[l] == o.from.x {
            let k = blocks[Int(i)]
            if !k.isMoved { return }
            var v = l == 0 ? k.motion.lowHalf : k.motion.highHalf
            if k.isGlobal, k.logs.x > 0, k.logs.y > 0, look.bend[Int(o.from.x)].kind.rawValue > 1 { v = global.lowHalf }
            v = rounded(v)
            if k.isNew { news += 1 }
            matches = 1
            add(SIMD4(v.x, v.y, 0, 0), weight)
        }
    }
    /// Looks at blocks nearby and at how others moved here, and puts the likeliest first.
    private mutating func findMotion(_ o: AV1Block, isBoth: Bool) {
        let x = Int(o.x), y = Int(o.y), wide = o.wide, high = o.high
        count = 0; news = 0; matches = 0
        global.lowHalf = globalMotion(Int(o.from.x), o); global.highHalf = isBoth ? globalMotion(Int(o.from.y), o) : .zero
        func isIn(_ x: Int, _ y: Int) -> Bool { x >= tileX.lowerBound && x < tileX.upperBound && y >= tileY.lowerBound && y < tileY.upperBound }
        func lookAbove(_ d: Int) {
            let r = y + (d < -1 ? d + y & 1 : d), side = d < -1 ? 1 - x & 1 : 0, end = min(min(wide, across - x), 16)
            var i = 0
            while i < end, isIn(x + side + i, r) {
                let k = map[r * across + x + side + i]
                let n = max(min(wide, 1 << Int(blocks[Int(k)].logs.x)), wide >= 16 ? 4 : d < -1 ? 2 : 1)
                add(k, o, isBoth, Int32(n * 2))
                i += n
            }
        }
        func lookLeft(_ d: Int) {
            let c = x + (d < -1 ? d + x & 1 : d), side = d < -1 ? 1 - y & 1 : 0, end = min(min(high, down - y), 16)
            var i = 0
            while i < end, isIn(c, y + side + i) {
                let k = map[(y + side + i) * across + c]
                let n = max(min(high, 1 << Int(blocks[Int(k)].logs.y)), high >= 16 ? 4 : d < -1 ? 2 : 1)
                add(k, o, isBoth, Int32(n * 2))
                i += n
            }
        }
        func lookAt(_ x: Int, _ y: Int) { if isIn(x, y), map[y * across + x] >= 0 { add(map[y * across + x], o, isBoth, 4) } }
        func matched() -> Int { let m = matches; matches = 0; return m }
        lookAbove(-1)
        var above = matched()
        lookLeft(-1)
        var left = matched()
        if max(wide, high) <= 16 { lookAt(x + wide, y - 1) }
        above |= matched()
        let close = above + left, near = count, hasNew = news > 0 ? 1 : 0
        for i in 0..<near { weights[i] += 640 }
        stillSet = 0
        if !field.isEmpty { lookBack(o, isBoth) }
        lookAt(x - 1, y - 1); above |= matched()
        lookAbove(-3); above |= matched()
        lookLeft(-3); left |= matched()
        if high > 1 { lookAbove(-5); above |= matched() }
        if wide > 1 { lookLeft(-5); left |= matched() }
        let all = above + left
        sort(0, near); sort(near, count)
        if count < 2 { findMore(o, isBoth) }
        switch close {
        case 0: newSet = min(all, 1); nearSet = all
        case 1: newSet = 3 - hasNew; nearSet = 2 + all
        default: newSet = 5 - hasNew; nearSet = 5
        }
        // Nothing comes from far outside of the picture.
        let border = SIMD2(128 + high * 32, 128 + wide * 32), low = SIMD2(-y * 32, -x * 32) &- border, most = SIMD2((down - high - y) * 32, (across - wide - x) * 32) &+ border
        func limited(_ v: V) -> V { V(Int16(truncatingIfNeeded: min(max(Int(v.x), low.x), most.x)), Int16(truncatingIfNeeded: min(max(Int(v.y), low.y), most.y))) }
        for i in 0..<count { found[i].lowHalf = limited(found[i].lowHalf); if isBoth { found[i].highHalf = limited(found[i].highHalf) } }
    }
    private mutating func sort(_ from: Int, _ to: Int) {
        var end = to
        while end > from {
            var last = from
            for i in from + 1..<max(end, from + 1) where weights[i - 1] < weights[i] { weights.swapAt(i - 1, i); found.swapAt(i - 1, i); last = i }
            end = last
        }
    }
    /// How other pictures moved here.
    private mutating func lookBack(_ o: AV1Block, _ isBoth: Bool) {
        let x = Int(o.x), y = Int(o.y), wide = o.wide, high = o.high
        func one(_ r: Int, _ c: Int) {
            let my = (y + r) | 1, mx = (x + c) | 1, isFirst = r == 0 && c == 0
            if mx < tileX.lowerBound || mx >= tileX.upperBound || my < tileY.lowerBound || my >= tileY.upperBound { return }
            if isFirst { stillSet = 1 }
            let f = field[(my >> 1) * (across / 2) + mx >> 1]
            if f.z == 0 { return }
            var v = SIMD4<Int16>.zero
            v.lowHalf = rounded(Self.scaled(f.lowHalf, Int(distances[Int(o.from.x)]), Int(f.z)))
            if isBoth { v.highHalf = rounded(Self.scaled(f.lowHalf, Int(distances[Int(o.from.y)]), Int(f.z))) }
            if isFirst {
                func isFar(_ k: Int) -> Bool { abs(Int(v[k]) - Int(global[k])) >= 16 }
                stillSet = isFar(0) || isFar(1) || isBoth && (isFar(2) || isFar(3)) ? 1 : 0
            }
            add(v, 2)
        }
        for r in stride(from: 0, to: min(high, 16), by: high >= 16 ? 4 : 2) { for c in stride(from: 0, to: min(wide, 16), by: wide >= 16 ? 4 : 2) { one(r, c) } }
        if high >= 2, high < 16, wide >= 2, wide < 16 {
            for i in 0..<3 {
                let r = i < 2 ? high : high - 2, c = i > 0 ? wide : -2, across = x & 15 + c
                if y & 15 + r < 16, across >= 0, across < 16 { one(r, c) }
            }
        }
    }
    /// If there are less than two, what comes from other pictures is taken too.
    private mutating func findMore(_ o: AV1Block, _ isBoth: Bool) {
        let x = Int(o.x), y = Int(o.y), n = min(min(min(16, o.wide), across - x), min(min(16, o.high), down - y))
        var same = InlineArray<4, V>(repeating: .zero), other = InlineArray<4, V>(repeating: .zero), sames = SIMD2(0, 0), others = SIMD2(0, 0)
        for pass in 0..<2 {
            var i = 0
            while i < n, count < 2 {
                let c = pass == 0 ? x + i : x - 1, r = pass == 0 ? y - 1 : y + i
                if c < tileX.lowerBound || c >= tileX.upperBound || r < tileY.lowerBound || r >= tileY.upperBound { break }
                let k = block(at: c, r)
                for l in 0..<2 where k.from[l] > 0 {
                    let f = Int(k.from[l]), v = l == 0 ? k.motion.lowHalf : k.motion.highHalf
                    /// Seen from the other side, it moves the other way.
                    func turned(_ to: Int) -> V { look.areLater >> UInt8(f) & 1 != look.areLater >> UInt8(max(to, 0)) & 1 ? 0 &- v : v }
                    if isBoth {
                        for s in 0..<2 {
                            if k.from[l] == o.from[s], sames[s] < 2 { same[s * 2 + sames[s]] = v; sames[s] += 1 } else if others[s] < 2 { other[s * 2 + others[s]] = turned(Int(o.from[s])); others[s] += 1 }
                        }
                    } else {
                        let t = turned(Int(o.from.x)), m = SIMD4(t.x, t.y, 0, 0)
                        var i = 0
                        while i < count, found[i] != m { i += 1 }
                        if i == count, count < 8 { found[i] = m; weights[i] = 2; count += 1 }
                    }
                }
                i += pass == 0 ? k.wide : k.high
            }
        }
        if !isBoth { for i in count..<max(2, count) { found[i] = global }; return }
        var pairs = InlineArray<2, SIMD4<Int16>>(repeating: global)
        for s in 0..<2 {
            var i = 0
            func put(_ v: V) { if s == 0 { pairs[i].lowHalf = v } else { pairs[i].highHalf = v }; i += 1 }
            for k in 0..<sames[s] { put(same[s * 2 + k]) }
            for k in 0..<others[s] where i < 2 { put(other[s * 2 + k]) }
        }
        if count == 1 { found[1] = pairs[0] == found[0] ? pairs[1] : pairs[0]; weights[1] = 2 } else { found[0] = pairs[0]; found[1] = pairs[1]; weights[0] = 2; weights[1] = 2 }
        count = 2
    }
    /// Whether a block above or at the left comes from another picture, so that it could be mixed with this one.
    private mutating func hasMovedNeighbor(_ o: AV1Block) -> Bool {
        let x = Int(o.x), y = Int(o.y)
        if o.hasUp { for c in stride(from: x, to: min(across, x + o.wide), by: 2) where blocks[Int(map[(y - 1) * across + c | 1])].from.x > 0 { return true } }
        if o.hasLeft { for r in stride(from: y, to: min(down, y + o.high), by: 2) where blocks[Int(map[(r | 1) * across + x - 1])].from.x > 0 { return true } }
        return false
    }
    /// How blocks nearby moved that come from the same picture.
    private mutating func findSamples(_ o: AV1Block) -> AV1Samples {
        let x = Int(o.x), y = Int(o.y), wide = o.wide, high = o.high
        var s = AV1Samples()
        func add(_ c: Int, _ r: Int) {
            if s.seen >= 8 || c < tileX.lowerBound || c >= tileX.upperBound || r < tileY.lowerBound || r >= tileY.upperBound { return }
            let i = map[r * across + c]
            if i < 0 { return }
            let k = blocks[Int(i)]
            if k.from.x == o.from.x, k.from.y == -1 { s.add(k, o) }
        }
        var hasCorner = true, hasRight = true
        if o.hasUp {
            let w = block(at: x, y - 1).wide
            if wide <= w {
                let off = -(x & (w - 1))
                if off < 0 { hasCorner = false }
                if off + w > wide { hasRight = false }
                add(x, y - 1)
            } else { var i = 0; while i < min(wide, across - x) { let n = min(wide, block(at: x + i, y - 1).wide); add(x + i, y - 1); i += n } }
        }
        if o.hasLeft {
            let h = block(at: x - 1, y).high
            if high <= h { if y & (h - 1) > 0 { hasCorner = false }; add(x - 1, y) } else { var i = 0; while i < min(high, down - y) { let n = min(high, block(at: x - 1, y + i).high); add(x - 1, y + i); i += n } }
        }
        if hasCorner { add(x - 1, y - 1) }
        if hasRight, max(wide, high) <= 16 { add(x + wide, y - 1) }
        if s.count == 0, s.seen > 0 { s.count = 1 }
        return s
    }

    // MARK: - Transforms

    /// Reads how large the transforms of a block are.
    @_lifetime(b: copy b)
    private mutating func readSizes(_ o: inout AV1Block, _ up: AV1Block, _ side: AV1Block, _ b: inout AV1Bits) {
        let x = Int(o.x), y = Int(o.y), lw = Int(o.logs.x), lh = Int(o.logs.y), most = min(max(lw, lh), 4)
        var w = min(lw, 4), h = min(lh, 4)
        /// How large those above and at the left are, or whole blocks that have no numbers.
        func above(_ c: Int, _ r: Int) -> Int {
            if r == y { if !o.hasUp { return 4 }; let k = block(at: c, r - 1); if k.isEmpty, k.isMoved { return Int(k.logs.x) } }
            return Int(sizes[(r - 1) * across + c]) & 7
        }
        func left(_ c: Int, _ r: Int) -> Int {
            if c == x { if !o.hasLeft { return 4 }; let k = block(at: c - 1, r); if k.isEmpty, k.isMoved { return Int(k.logs.y) } }
            return Int(sizes[r * across + c - 1]) >> 3
        }
        func fill(_ c: Int, _ r: Int, _ wide: Int, _ high: Int, _ t: UInt8) { for i in r..<min(r + high, down) { for k in c..<min(c + wide, across) { sizes[i * across + k] = t } } }
        if o.isLossless { fill(x, y, o.wide, o.high, 0); return }
        if look.choosesSizes, o.size > 0, o.isMoved, !o.isEmpty {
            func tree(_ c: Int, _ r: Int, _ w: Int, _ h: Int, _ depth: Int, _ b: inout AV1Bits) {
                if c >= across || r >= down { return }
                let up = max(w, h)
                if up > 0, depth < 2, b.flag(AV1Odds.split + ((up != most ? 3 : 0) + (4 - most) * 6 + (above(c, r) < w ? 1 : 0) + (left(c, r) < h ? 1 : 0)) * 2) {
                    let sw = w >= h ? w - 1 : w, sh = h >= w ? h - 1 : h
                    for i in stride(from: 0, to: 1 << h, by: 1 << sh) { for k in stride(from: 0, to: 1 << w, by: 1 << sw) { tree(c + k, r + i, sw, sh, depth + 1, &b) } }
                } else { o.transform = UInt8(h << 3 | w); fill(c, r, 1 << w, 1 << h, o.transform) }
            }
            for r in stride(from: y, to: y + o.high, by: 1 << h) { for c in stride(from: x, to: x + o.wide, by: 1 << w) { tree(c, r, w, h, 0, &b) } }
            return
        }
        if look.choosesSizes, o.size > 0, !o.isEmpty || !o.isMoved {
            let a = !o.hasUp ? -1 : up.isMoved ? Int(up.logs.x) : above(x, y), l = !o.hasLeft ? -1 : side.isMoved ? Int(side.logs.y) : left(x, y)
            let at = AV1Odds.depth + ((most - 1) * 3 + (a >= w ? 1 : 0) + (l >= h ? 1 : 0)) * 4
            // There can only be two ways for the smallest.
            for _ in 0..<(most == 1 ? twoWays(at, &b) : b.few(at, 3)) { let k = max(w, h); if w == k { w -= 1 }; if h == k { h -= 1 } }
        }
        o.transform = UInt8(h << 3 | w)
        fill(x, y, o.wide, o.high, o.transform)
    }
    /// One of two ways where there is room for three.
    @_lifetime(b: copy b)
    private mutating func twoWays(_ at: Int, _ b: inout AV1Bits) -> Int {
        let n = b.odds[at + 3]
        b.odds[at + 1] = n
        let v = b.bit(at)
        b.odds[at + 3] = b.odds[at + 1]; b.odds[at + 1] = 0
        return v
    }
    /// There are no numbers here.
    private mutating func clear(_ o: AV1Block) {
        let x = Int(o.x), y = Int(o.y)
        for p in 0..<(o.hasColor ? 3 : 1) {
            let half = p > 0 ? 1 : 0
            for i in x >> half..<min((x + o.wide) >> half, (across + 31) >> half) { someAbove[p * room + i] = 0 }
            for i in y >> half..<(y + o.high) >> half { someLeft[p * 32 + i & 31] = 0 }
        }
    }
    /// Reads all numbers of a block.
    @_lifetime(b: copy b)
    private mutating func readNumbers(_ o: inout AV1Block, _ cols: Int, _ rows: Int, _ b: inout AV1Bits) {
        let x = Int(o.x), y = Int(o.y), wide = o.wide, high = o.high
        setSteps(Int(o.segment))
        for cy in stride(from: 0, to: high, by: 16) { for cx in stride(from: 0, to: wide, by: 16) {
            let w = min(wide, 16), h = min(high, 16)
            if o.isMoved, !o.isLossless {
                // Those that were cut are written in the same order.
                func tree(_ c: Int, _ r: Int, _ w: Int, _ h: Int, _ b: inout AV1Bits) {
                    if c >= across || r >= down { return }
                    let t = Int(sizes[r * across + c])
                    if w <= t & 7, h <= t >> 3 { transform(o, 0, c, r, w, h, &b); return }
                    let sw = w >= h ? w - 1 : w, sh = h >= w ? h - 1 : h
                    for i in stride(from: 0, to: 1 << h, by: 1 << sh) { for k in stride(from: 0, to: 1 << w, by: 1 << sw) { tree(c + k, r + i, sw, sh, &b) } }
                }
                tree(x + cx, y + cy, min(Int(o.logs.x), 4), min(Int(o.logs.y), 4), &b)
            } else {
                let tw = Int(o.transform) & 7, th = Int(o.transform) >> 3
                for r in stride(from: y + cy, to: min(y + cy + h, down), by: 1 << th) { for c in stride(from: x + cx, to: min(x + cx + w, across), by: 1 << tw) { transform(o, 0, c, r, tw, th, &b) } }
            }
            if !o.hasColor { continue }
            let (tw, th) = o.colorTransform, cw = max(w >> 1, 1), ch = max(h >> 1, 1), sx = (x + cx) >> 1, sy = (y + cy) >> 1
            for p in 1..<3 {
                for r in stride(from: sy, to: min(sy + ch, down >> 1), by: 1 << th) { for c in stride(from: sx, to: min(sx + cw, across >> 1), by: 1 << tw) { transform(o, p, c, r, tw, th, &b) } }
            }
        } }
    }

    /// Reads one transform.
    /// - Parameters:
    ///   - x: Where it is, in units of 4 pixels of its plane.
    ///   - lw: How large it is, as a power of 2 from 4 pixels on.
    @_lifetime(b: copy b)
    private mutating func transform(_ o: AV1Block, _ p: Int, _ x: Int, _ y: Int, _ lw: Int, _ lh: Int, _ b: inout AV1Bits) {
        let half = p > 0 ? 1 : 0, wide = min(1 << lw, across >> half - x), high = min(1 << lh, down >> half - y), above = p * room + x, side = p * 32 + y & 31
        if filled + 1100 > numbers.count { numbers += [UInt32](repeating: 0, count: numbers.count) }
        let up = max(lw, lh), low = min(lw, lh), kindOfSize = (low + up + 1) >> 1
        // Whether there are any, by those nearby.
        var set = 0, sign = 0
        do {
            var a: UInt8 = 0, l: UInt8 = 0, all: UInt8 = 0
            for i in 0..<wide { let v = someAbove[above + i]; a = max(a, v & 63); all |= v; sign += Int(v >> 7) - Int(v >> 6 & 1) }
            let aAny = all
            all = 0
            for i in 0..<high { let v = someLeft[side + i]; l = max(l, v & 63); all |= v; sign += Int(v >> 7) - Int(v >> 6 & 1) }
            if p == 0 {
                let most = max(a, l), least = min(a, l)
                set = Int(o.logs.x) == lw && Int(o.logs.y) == lh ? 0 : most == 0 ? 1 : least == 0 ? most > 3 ? 3 : 2 : most <= 3 ? 4 : least <= 3 ? 5 : 6
            } else {
                let isPart = max(Int(o.logs.x) - 1, 0) + max(Int(o.logs.y) - 1, 0) > lw + lh
                set = (aAny != 0 ? 1 : 0) + (all != 0 ? 1 : 0) + (isPart ? 10 : 7)
            }
        }
        var some: UInt8 = 0
        if b.flag(AV1Odds.isEmpty + (kindOfSize * 13 + set) * 2) {
            if p == 0 { setKind(0, x, y, lw, lh) }
            numbers[filled] = 0; filled += 1
        } else {
            let kind = self.kind(o, p, x, y, lw, lh, &b)
            if p == 0 { setKind(kind, x, y, lw, lh) }
            some = readNumbers(p, kind, lw, lh, kindOfSize, sign < 0 ? 1 : sign > 0 ? 2 : 0, o.isLossless, &b)
        }
        for i in 0..<wide { someAbove[above + i] = some }
        for i in 0..<high { someLeft[side + i] = some }
    }
    /// Remembers the kind for the colours.
    @inline(__always) private mutating func setKind(_ kind: UInt8, _ x: Int, _ y: Int, _ lw: Int, _ lh: Int) {
        for r in 0..<1 << lh { for c in 0..<1 << lw { kinds[((y &+ r) & 31) &* 32 &+ (x &+ c) & 31] = kind } }
    }
    /// Which transform it is, see `AV1Transforms`.
    @_lifetime(b: copy b)
    private mutating func kind(_ o: AV1Block, _ p: Int, _ x: Int, _ y: Int, _ lw: Int, _ lh: Int, _ b: inout AV1Bits) -> UInt8 {
        let up = max(lw, lh), low = min(lw, lh)
        if up > 3 || o.isLossless { return 0 }
        // How many there are to choose from.
        let set = o.isMoved ? look.hasFewKinds || up == 3 ? 2 : low == 2 ? 12 : 16 : up == 3 ? 1 : look.hasFewKinds || low == 2 ? 5 : 7
        if p > 0 {
            let isIn: UInt16 = o.isMoved ? set == 2 ? 0x0201 : set == 12 ? 0x0FFF : 0xFFFF : set == 1 ? 1 : set == 5 ? 0x020F : 0x0E0F
            let forModes: InlineArray<14, UInt8> = [0, 1, 2, 0, 3, 1, 2, 2, 1, 3, 1, 2, 3, 0]
            let k = o.isMoved ? kinds[(max(Int(o.y), y * 2) & 31) * 32 + max(Int(o.x), x * 2) & 31] : forModes[Int(o.colorMode)]
            return isIn >> UInt16(k) & 1 == 1 ? k : 0
        }
        if set == 1 || look.quality(Int(o.segment), look.quality) == 0 { return 0 }
        if o.isMoved {
            switch set {
            case 2: return b.flag(AV1Odds.kind2 + low * 2) ? 0 : 9
            case 12: return ([9, 10, 11, 0, 1, 2, 4, 5, 3, 6, 7, 8] as InlineArray<12, UInt8>)[b.many(AV1Odds.kind12, 12, 16)]
            default: return ([9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 4, 5, 3, 6, 7, 8] as InlineArray<16, UInt8>)[b.many(AV1Odds.kind16 + low * 16, 16, 16)]
            }
        }
        let mode = o.smooth > 0 ? ([0, 1, 2, 6, 0] as InlineArray<5, Int>)[Int(o.smooth) - 1] : Int(o.mode)
        if set == 5 { return ([9, 0, 3, 1, 2] as InlineArray<5, UInt8>)[b.many(AV1Odds.kind5 + (low * 13 + mode) * 8, 5, 8)] }
        return ([9, 0, 10, 11, 3, 1, 2] as InlineArray<7, UInt8>)[b.many(AV1Odds.kind7 + (low * 13 + mode) * 8, 7, 8)]
    }

    /// Reads the numbers of a transform, from the last one to the first, and then their signs from the first to the last.
    /// - Returns: What those that follow want to know.
    @_lifetime(b: copy b)
    private mutating func readNumbers(_ p: Int, _ kind: UInt8, _ lw: Int, _ lh: Int, _ kindOfSize: Int, _ sign: Int, _ isLossless: Bool, _ b: inout AV1Bits) -> UInt8 {
        let color = p > 0 ? 1 : 0, w = min(lw, 3), h = min(lh, 3), many = w + h
        // Whether it only goes along or only down.
        let direction = kind < 10 ? 0 : kind & 1 == 1 ? 1 : 2
        let row = many < 5 ? many * 4 + color * 2 + (direction == 0 ? 0 : 1) : 20 + (many - 5) * 2 + color
        let last = b.many(AV1Odds.end + row * 16, 5 + many, 16) + 1
        var end = last
        if last > 1 {
            end = 1 << (last - 2) + 1
            if last > 2 {
                if b.flag(AV1Odds.endBit + ((kindOfSize * 2 + color) * 9 + last - 3) * 2) { end += 1 << (last - 3) }
                if last > 3 { end += b.number(last - 3) }
            }
        }
        let scan = scans.starts[w == 3 && h == 3 && lw != lh ? lw > lh ? 49 : 48 : (h * 4 + w) * 3 + direction], step = 1 << (w + 2) + 4, first = filled + 1
        let odds = AV1Odds.number + (kindOfSize * 2 + color) * 168, moreOdds = AV1Odds.more + (min(kindOfSize, 3) * 2 + color) * 84
        var n = first
        do {
            let c = end - 1, e = scans.all[scan + c], all = 16 << many, set = c == 0 ? 0 : c <= all / 8 ? 1 : c <= all / 4 ? 2 : 3
            var v = b.few(AV1Odds.lastNumber + ((kindOfSize * 2 + color) * 4 + set) * 4, 3) + 1
            if v == 3 { v = Self.more(v, moreOdds + (c == 0 ? 0 : Int(e >> 27)) * 4, &b) }
            levels[Int(e >> 10 & 2047)] = UInt8(truncatingIfNeeded: v | min(v, 3) << 6)
            numbers[n] = UInt32(truncatingIfNeeded: v) << 10 | e & 1023; n += 1
            if c > 0 {
                switch direction {
                case 0: n = readRest(0, scan, c, step, odds, moreOdds, n, &b)
                case 1: n = readRest(1, scan, c, step, odds, moreOdds, n, &b)
                default: n = readRest(2, scan, c, step, odds, moreOdds, n, &b)
                }
            }
            for i in scan..<scan + end { levels[Int(scans.all[i] >> 10 & 2047)] = 0 }
        }
        // Signs, and the largest ones with all that is missing.
        let s = steps[p], most = 1 << (7 + film.bits), fine = (lw + lh + 4 > 10 ? 1 : 0) + (lw + lh + 4 > 8 ? 1 : 0)
        let level = matrixLevels[p], factors = level < 15 && kind < 9 && !isLossless ? matrixStarts[p * 16 + h * 4 + w] : -1
        var sum = 0, category: UInt8 = 0, i = n - 1
        while i >= first {
            let e = numbers[i], place = Int(e & 1023)
            var v = Int(e >> 10)
            let isNegative = place == 0 ? b.flag(AV1Odds.firstSign + (color * 3 + sign) * 2) : b.half() == 1
            if place == 0 { category = isNegative ? 64 : 128 }
            if v > 14 {
                var length = 1
                while length < 21, b.half() == 0 { length += 1 }
                v = (1 << (length - 1) | b.number(length - 1) + 14) & 0xFFFFF
            }
            sum += v
            var q = Int(place == 0 ? s.x : s.y)
            if factors >= 0 { q = (q * Int(matrices[factors + place]) + 16) >> 5 }
            let d = min((v * q & 0xFFFFFF) >> fine, isNegative ? most : most - 1)
            numbers[i] = UInt32(bitPattern: Int32(truncatingIfNeeded: isNegative ? -d : d)) << 10 | e & 1023
            i -= 1
        }
        numbers[filled] = UInt32(n - first) | UInt32(kind) << 16
        filled = n
        return UInt8(min(sum, 63)) | category
    }
    /// Numbers that are larger than 2 go on up to 15.
    @inline(__always) @_lifetime(b: copy b)
    private static func more(_ from: Int, _ at: Int, _ b: inout AV1Bits) -> Int {
        var v = from
        for _ in 0..<4 { let m = b.few(at, 4); v &+= m; if m < 3 { break } }
        return v
    }
    /// Reads all numbers before the last one. How large each is depends on those that come after it.
    /// - Parameter direction: Is known where this is used, so that there are three of these.
    @inline(__always) @_lifetime(b: copy b)
    private mutating func readRest(_ direction: Int, _ scan: Int, _ last: Int, _ step: Int, _ odds: Int, _ moreOdds: Int, _ first: Int, _ b: inout AV1Bits) -> Int {
        var n = first, c = last &- 1
        while c >= 0 {
            let e = scans.all[scan &+ c], at = Int(e &>> 10 & 2047)
            // Each has its size in the lowest six bits, and above that up to 3.
            var near = Int(levels[at &+ 1]) &+ Int(levels[at &+ step]), sum: Int
            switch direction {
            case 0: near &+= Int(levels[at &+ step &+ 1]); sum = near &+ Int(levels[at &+ 2]) &+ Int(levels[at &+ 2 &* step])
            case 1: near &+= Int(levels[at &+ 2]); sum = near &+ Int(levels[at &+ 3]) &+ Int(levels[at &+ 4])
            default: near &+= Int(levels[at &+ 2 &* step]); sum = near &+ Int(levels[at &+ 3 &* step]) &+ Int(levels[at &+ 4 &* step])
            }
            let set = c == 0 && direction == 0 ? 0 : (sum > 512 ? 4 : (sum &+ 64) &>> 7) &+ Int(e &>> 21 & 63)
            var v = b.few(odds &+ set &* 4, 4)
            if v == 3 {
                let m = near & 63
                v = Self.more(3, moreOdds &+ ((m > 12 ? 6 : (m &+ 1) &>> 1) &+ (c == 0 ? 0 : Int(e &>> 27))) &* 4, &b)
            }
            // Written even if there is nothing, since that can't be guessed. The next one is then written over it.
            levels[at] = UInt8(truncatingIfNeeded: v | min(v, 3) &<< 6)
            numbers[n] = UInt32(truncatingIfNeeded: v) &<< 10 | e & 1023; n &+= v > 0 ? 1 : 0
            c &-= 1
        }
        return n
    }
}

extension AV1Block {
    /// How large the transforms of its colours are.
    var colorTransform: (Int, Int) { isLossless ? (0, 0) : (min(max(Int(logs.x) - 1, 0), 3), min(max(Int(logs.y) - 1, 0), 3)) }
}

/// In which order numbers are written, for each size and direction.
struct AV1Scans {
    /// For each number its place in the lowest ten bits. From bit 10 on there is where it is if every row has four more, from bit 21 on which odds it has,
    /// and from bit 27 on which odds large ones have.
    private(set) var all: [UInt32] = [], starts = InlineArray<50, Int>(repeating: 0)

    init() {
        // The last two are for 32 by 64 and 64 by 32, which have as many numbers as 32 by 32, but other odds.
        for i in 0..<50 {
            let w = i > 47 ? 3 : i / 3 & 3, h = i > 47 ? 3 : i / 12, direction = i > 47 ? 0 : i % 3, wide = 4 << w, high = 4 << h, shape = i == 48 ? -1 : i == 49 ? 1 : w - h
            if abs(w - h) > 2 || direction > 0 && max(w, h) == 3 { continue }
            starts[i] = all.count
            func add(_ r: Int, _ c: Int) {
                var set = 0, large = 0
                switch direction {
                case 0:
                    // By how near it is to the corner, and in which direction there are more.
                    let far = r + c < 4 ? 6 : 21
                    set = shape == 0 ? r + c < 2 ? 1 : far : shape < 0 ? r < 2 ? 11 : far : c < 2 ? 16 : far
                    large = r < 2 && c < 2 ? 7 : 14
                case 1: set = 26 + 5 * min(c, 2); large = c == 0 ? 7 : 14
                default: set = 26 + 5 * min(r, 2); large = r == 0 ? 7 : 14
                }
                all.append(UInt32(r * wide + c) | UInt32(r * (wide + 4) + c) << 10 | UInt32(set) << 21 | UInt32(large) << 27)
            }
            switch direction {
            case 1: for c in 0..<wide { for r in 0..<high { add(r, c) } }
            case 2: for r in 0..<high { for c in 0..<wide { add(r, c) } }
            default:
                for d in 0..<wide + high - 1 {
                    let rows = max(0, d - wide + 1)...min(d, high - 1)
                    // Squares go to and fro, all others along the shorter side.
                    if w == h ? d & 1 == 0 : w > h { for r in rows.reversed() { add(r, d - r) } } else { for r in rows { add(r, d - r) } }
                }
            }
        }
    }
}

/// How blocks nearby moved, to find out how one is bent.
struct AV1Samples {
    /// How many there are that moved much like it, and how many there were in all.
    var count = 0, seen = 0
    /// Where the middle of each is, down and across, and where it comes from, in eighths of a pixel.
    private var all = InlineArray<8, SIMD4<Int>>(repeating: .zero)

    mutating func add(_ k: AV1Block, _ o: AV1Block) {
        let y = (Int(k.y) * 4 + k.high * 2 - 1) * 8, x = (Int(k.x) * 4 + k.wide * 2 - 1) * 8, dy = Int(k.motion.x), dx = Int(k.motion.y)
        let isNear = abs(dy - Int(o.motion.x)) + abs(dx - Int(o.motion.y)) <= min(max(4 * max(o.wide, o.high), 16), 112)
        seen += 1
        if !isNear, seen > 1 { return }
        all[count] = SIMD4(y, x, y + dy, x + dx)
        if isNear { count += 1 }
    }
    /// What fits best to all of them, if there is anything.
    func bend(_ o: AV1Block) -> Bend? {
        let my = Int(o.y) * 4 + o.high * 2 - 1, mx = Int(o.x) * 4 + o.wide * 2 - 1, dy = Int(o.motion.x), dx = Int(o.motion.y)
        var a = SIMD3(0, 0, 0), bx = SIMD2(0, 0), by = SIMD2(0, 0)
        func product(_ a: Int, _ b: Int) -> Int { (a * b) >> 2 + a + b }
        for i in 0..<count {
            let s = all[i], sy = s[0] - my * 8, sx = s[1] - mx * 8, ty = s[2] - my * 8 - dy, tx = s[3] - mx * 8 - dx
            if abs(sx - tx) >= 256 || abs(sy - ty) >= 256 { continue }
            a &+= SIMD3(product(sx, sx) + 8, product(sx, sy) + 4, product(sy, sy) + 8)
            bx &+= SIMD2(product(sx, tx) + 8, product(sy, tx) + 4); by &+= SIMD2(product(sx, ty) + 4, product(sy, ty) + 8)
        }
        let whole = a.x * a.z - a.y * a.y
        if whole == 0 { return nil }
        var (factor, shift) = Bend.divisor(whole)
        shift -= 16
        if shift < 0 { factor = factor << -shift; shift = 0 }
        func scaled(_ v: Int, _ middle: Int) -> Int { min(max(Bend.rounded(v &* factor, shift), middle - 8191), middle + 8191) }
        let v2 = scaled(a.z * bx.x - a.y * bx.y, 65536), v3 = scaled(a.x * bx.y - a.y * bx.x, 0), v4 = scaled(a.z * by.x - a.y * by.y, 0), v5 = scaled(a.x * by.y - a.y * by.x, 65536)
        func limited(_ v: Int) -> Int32 { Int32(min(max(v, -(1 << 23)), 1 << 23 - 1)) }
        let b = Bend(kind: .any, v: SIMD8(limited(dx * 8192 - (mx * (v2 - 65536) + my * v3)), limited(dy * 8192 - (mx * v4 + my * (v5 - 65536))), Int32(v2), Int32(v3), Int32(v4), Int32(v5), 0, 0))
        return b.slants == nil ? nil : b
    }
}
extension Bend {
    /// A number to multiply with instead of dividing by another one, and how far to shift after that.
    static func divisor(_ d: Int) -> (Int, Int) {
        let n = 63 - abs(d).leadingZeroBitCount, e = abs(d) - 1 << n, f = n > 8 ? (e + 1 << (n - 9)) >> (n - 8) : e << (8 - n)
        return (d < 0 ? -AV1Tables.inverse(f) : AV1Tables.inverse(f), n + 14)
    }
    /// Divides by a power of 2, and rounds away from zero.
    static func rounded(_ v: Int, _ shift: Int) -> Int { shift == 0 ? v : v < 0 ? -((-v + 1 << (shift - 1)) >> shift) : (v + 1 << (shift - 1)) >> shift }
    /// The same in two steps, first along the rows and then down: how much each pixel to the right and each row changes both. None if it's too much.
    var slants: SIMD4<Int32>? {
        func limited(_ v: Int) -> Int { Self.rounded(min(max(v, -32768), 32767), 6) << 6 }
        if v[2] <= 0 { return nil }
        let v = SIMD8<Int>(truncatingIfNeeded: self.v), (factor, shift) = Self.divisor(v[2])
        let a = limited(v[2] - 65536), b = limited(v[3]), c = limited(Self.rounded(v[4] << 16 * factor, shift)), d = limited(v[5] - Self.rounded(v[3] * v[4] * factor, shift) - 65536)
        if 4 * abs(a) + 7 * abs(b) >= 65536 || 4 * abs(c) + 4 * abs(d) >= 65536 { return nil }
        return SIMD4(Int32(a), Int32(b), Int32(c), Int32(d))
    }
}
