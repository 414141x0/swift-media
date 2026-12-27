// Film/VP9Reading.swift
// Reads all that is said about the blocks of a VP9 picture, before any of it is drawn.

/// A piece of a picture that is made in one way.
struct VP9Block: Sendable {
    /// Where it is, and how large, in pieces of 8 pixels.
    var x: UInt16, y: UInt16, wide: UInt8, high: UInt8
    /// Whether 8 by 8 pixels are cut into four or two: 1 lies in two halves, 2 stands, 3 is all four.
    var shape: UInt8
    /// How large its transforms are, as powers of 2 from 4 on.
    var size: UInt8 = 0, colorSize: UInt8 = 0
    /// Whether there are no numbers for it.
    var isEmpty = false
    /// How each quarter is filled, and how its colours are.
    var modes = SIMD4<UInt8>.zero, colorMode: UInt8 = 0
    /// Which pictures it comes from, from how far away, and what is between their pixels.
    var from = SIMD2<UInt8>.zero, filter: UInt8 = 0
    var motion = SIMD4<Int16>.zero
    /// Where the motion of its quarters is.
    var parts = -1
    /// How much its edges are softened.
    var level: UInt8 = 0
}

/// Reads one picture after the other. It keeps its room.
struct VP9Reader: ~Copyable {
    typealias V = SIMD2<Int16>
    /// What later blocks ask of those next to them: the pictures they come from, whether they are empty, the size of transforms, the filter,
    /// whether their segment was guessed, and how the two nearest quarters are filled.
    typealias Near = SIMD8<UInt8>
    /// How often everything happened: the numbers by what `odds` has for them, how often it was asked whether more follow, and then all choices.
    typealias Counts = InlineArray<3302, UInt32>
    /// What there is of 64 rows of one tile.
    struct Part: Sendable { var blocks = 0..<0, numbers = 0 }

    /// All blocks, the motion of those with several, and all numbers.
    ///
    /// For each transform there is first how many numbers follow, and then each with its place in the lowest ten bits.
    private(set) var blocks: [VP9Block] = [], motions: [SIMD4<Int16>] = [], numbers = [UInt32](repeating: 0, count: 1 << 16)
    /// Rows of 64 pixels, tile by tile.
    private(set) var parts: [Part] = [], columns = 1
    /// Where each column of tiles begins.
    private(set) var firsts: [Int] = []

    private var look = VP9Look(), filled = 0
    private var moves: [Travel] = [], marks: [UInt8] = [], oldMoves: [Travel] = [], oldMarks: [UInt8] = []
    private var above: [Near] = [], left = InlineArray<8, Near>(repeating: .zero)
    /// How blocks nearby were cut.
    private var cutsAbove: [UInt8] = [], cutsLeft = InlineArray<8, UInt8>(repeating: 0)
    /// Whether blocks of 4 nearby had numbers: of the brightness, and from `colorAt` on of each colour. At the left there are 24 for each.
    private var someAbove: [UInt8] = [], someLeft = InlineArray<72, UInt8>(repeating: 0), colorAt = 0
    private var odds = VP9Tables.odds, counts = Counts(repeating: 0), seen = InlineArray<1024, UInt8>(repeating: 0)
    /// The largest transform there is, or 4 if each block says so. Whether blocks come from one picture, from two, or say so.
    private var largest = 0, mix = 0, fixed: UInt8 = 0, others = SIMD2<UInt8>.zero
    /// Where the tile begins and ends.
    private var tile = 0..<0
    private var steps = InlineArray<8, SIMD4<Int32>>(repeating: .zero), levels = InlineArray<64, UInt8>(repeating: 0)
    private let orders = VP9Tables.steps, large = VP9Tables.allLarge, trees = VP9Tables.trees, near = VP9Tables.near
    private let modesAlone = VP9Tables.modesAlone, colorModesAlone = VP9Tables.colorModesAlone, cutsAlone = VP9Tables.cutsAlone

    init() {}

    /// Reads a picture, and returns what those need that follow. The bands of earlier ones must be there.
    mutating func read(_ j: VP9Job) -> Band {
        let l = j.look, before = j.odds?.band(0).odds ?? VP9Tables.odds
        look = l; odds = before; counts = Counts(repeating: 0)
        blocks.removeAll(keepingCapacity: true); motions.removeAll(keepingCapacity: true); parts.removeAll(keepingCapacity: true); filled = 0
        oldMoves = j.moves?.band(0).moves ?? []; oldMarks = j.map?.band(0).marks ?? []
        moves = l.isAlone ? [] : [Travel](repeating: Travel(), count: l.across * l.down)
        marks = l.readsMap ? [UInt8](repeating: 0, count: l.across * l.down) : []
        let wide = (l.across + 7) & ~7
        above = [Near](repeating: .zero, count: wide); cutsAbove = [UInt8](repeating: 0, count: wide)
        colorAt = 2 * wide + 8; someAbove = [UInt8](repeating: 0, count: 3 * colorAt)
        for s in 0..<8 {
            let (y, c) = l.steps(segment: s)
            steps[s] = SIMD4(lowHalf: y, highHalf: c)
            for from in 0..<4 { for still in 0..<2 { levels[s * 8 + from * 2 + still] = UInt8(l.level(segment: s, from: from, isStill: still == 1)) } }
        }
        let d = j.data.span.bytes
        do {
            var b = LikelyBits(d.extracting(l.head))
            _ = b.next(128)
            readOdds(&b)
        }
        let across = VP9Look.tiles(l.across, l.columns), down = VP9Look.tiles(l.down, l.rows)
        columns = across.count - 1; firsts = across
        parts = [Part](repeating: Part(), count: (l.down + 7) / 8 * columns)
        var at = l.body.lowerBound
        for r in 1..<down.count {
            for c in 1..<across.count {
                var size = l.body.upperBound - at
                if r < down.count - 1 || c < across.count - 1 {
                    // What is missing counts as zeros.
                    let n = size < 4 ? 0 : Int(d.load(fromByteOffset: at, as: UInt32.self, .bigEndian))
                    at += min(size, 4); size = min(n, l.body.upperBound - at)
                }
                var b = LikelyBits(d.extracting(at..<at + size))
                at += size
                _ = b.next(128)
                tile = across[c - 1]..<across[c]
                for y in stride(from: down[r - 1], to: down[r], by: 8) {
                    left = InlineArray(repeating: .zero); cutsLeft = InlineArray(repeating: 0)
                    someLeft = InlineArray(repeating: 0)
                    let first = blocks.count, number = filled
                    for x in stride(from: tile.lowerBound, to: tile.upperBound, by: 8) { cut(x, y, 3, &b) }
                    parts[y / 8 * columns + c - 1] = Part(blocks: first..<blocks.count, numbers: number)
                }
            }
        }
        if l.teaches { learn(before) }
        let made = Band(marks: marks, moves: moves, odds: odds)
        moves = []; marks = []; oldMoves = []; oldMarks = []
        return made
    }

    // MARK: - Odds

    /// Reads how the odds of this picture differ from those it begins with.
    @_lifetime(b: copy b)
    private mutating func readOdds(_ b: inout LikelyBits) {
        func change(_ i: Int, _ b: inout LikelyBits) {
            guard b.next(252) else { return }
            var v = !b.next(128) ? b.number(4) : !b.next(128) ? 16 + b.number(4) : !b.next(128) ? 32 + b.number(5) : 64 + b.number(7)
            if v >= 129 { v = 2 * v - 129 + b.bit(128) }
            // Small changes are written as one step up or down, seen from the nearer end.
            v = Int(VP9Tables.changes[min(v, 254)])
            let old = Int(odds[i]) - 1
            func moved(_ m: Int) -> Int { v > 2 * m ? v : v & 1 == 1 ? m - (v + 1) >> 1 : m + v >> 1 }
            odds[i] = UInt8(truncatingIfNeeded: 2 * old <= 255 ? 1 + moved(old) : 255 - moved(254 - old))
        }
        func changeAll(_ c: VP9Choice, _ b: inout LikelyBits) { for i in 0..<c.sets * (c.ways - 1) { change(c.odds + i, &b) } }
        func replace(_ i: Int, _ b: inout LikelyBits) { if b.next(252) { odds[i] = UInt8(b.number(7) << 1 | 1) } }
        largest = 0
        if !look.isLossless { largest = b.number(2); if largest == 3 { largest += b.bit(128) } }
        if largest == 4 { changeAll(VP9Tables.size8, &b); changeAll(VP9Tables.size16, &b); changeAll(VP9Tables.size32, &b) }
        for size in 0...min(largest, 3) where b.next(128) {
            // The first place of each kind has only three situations.
            for i in 0..<576 where i & 3 < 3 && !(i / 24 % 6 == 0 && i % 24 >= 12) { change(size * 576 + i, &b) }
        }
        changeAll(VP9Tables.skip, &b)
        mix = 0
        if look.isAlone { return }
        changeAll(VP9Tables.ways, &b)
        if look.filter == 4 { changeAll(VP9Tables.filters, &b) }
        changeAll(VP9Tables.moves, &b)
        let t = look.isTurned
        if t[2] != t[1] || t[3] != t[1] {
            mix = b.next(128) ? 1 + b.bit(128) : 0
            (fixed, others) = t[1] == t[2] ? (3, SIMD2(1, 2)) : t[1] == t[3] ? (2, SIMD2(1, 3)) : (1, SIMD2(2, 3))
        }
        if mix == 2 { changeAll(VP9Tables.both, &b) }
        if mix != 1 { changeAll(VP9Tables.single, &b) }
        if mix != 0 { changeAll(VP9Tables.second, &b) }
        changeAll(VP9Tables.modes, &b)
        changeAll(VP9Tables.cuts, &b)
        for i in 0..<3 { replace(VP9Tables.joints.odds + i, &b) }
        for i in 0..<2 {
            replace(VP9Tables.signs.odds + i, &b)
            for k in 0..<10 { replace(VP9Tables.classes.odds + i * 10 + k, &b) }
            replace(VP9Tables.firsts.odds + i, &b)
            for k in 0..<10 { replace(VP9Tables.bits.odds + i * 10 + k, &b) }
        }
        for i in 0..<2 {
            for k in 0..<6 { replace(VP9Tables.firstQuarters.odds + i * 6 + k, &b) }
            for k in 0..<3 { replace(VP9Tables.quarters.odds + i * 3 + k, &b) }
        }
        if look.hasEighths { for i in 0..<2 { replace(VP9Tables.firstEighths.odds + i, &b); replace(VP9Tables.eighths.odds + i, &b) } }
    }
    /// Moves the odds towards how often everything happened.
    /// - Parameter before: What they were before this picture changed them.
    private mutating func learn(_ before: [UInt8]) {
        func merged(_ p: UInt8, _ a: UInt32, _ b: UInt32, _ most: Int, _ factor: Int) -> UInt8 {
            let a = Int(a), n = a + Int(b)
            if n == 0 { return p }
            let new = min(max((a * 256 + n >> 1) / n, 1), 255), f = factor * min(n, most) / most
            return UInt8((Int(p) * (256 - f) + new * f + 128) >> 8)
        }
        let factor = look.learnsFast ? 128 : 112
        for i in stride(from: 0, to: 2304, by: 4) {
            let zero = counts[i], one = counts[i + 1], more = counts[i + 2], all = counts[2304 + i / 4]
            // How often it was asked whether anything follows. That isn't done after a zero.
            let none = counts[i + 3]
            odds[i] = merged(before[i], none, all - none, 24, factor)
            odds[i + 1] = merged(before[i + 1], zero, one + more, 24, factor)
            odds[i + 2] = merged(before[i + 2], one, more, 24, factor)
        }
        if look.isAlone { return }
        func adapt(_ c: VP9Choice) {
            for s in 0..<c.sets {
                let p = c.odds + s * (c.ways - 1), n = 2880 + c.counts + s * c.ways
                /// How often a part of the tree was reached.
                func total(_ i: Int) -> UInt32 {
                    func side(_ i: Int) -> UInt32 { let t = Int(trees[c.tree + i]); return t <= 0 ? counts[n - t] : total(t) }
                    let a = side(i), b = side(i + 1)
                    odds[p + i / 2] = merged(before[p + i / 2], a, b, 20, 128)
                    return a + b
                }
                _ = total(0)
            }
        }
        for c in [VP9Tables.moves, VP9Tables.both, VP9Tables.second, VP9Tables.single, VP9Tables.ways, VP9Tables.modes, VP9Tables.colorModes, VP9Tables.cuts, VP9Tables.skip] { adapt(c) }
        if look.filter == 4 { adapt(VP9Tables.filters) }
        if largest == 4 {
            // For the larger ones, each bit is counted by itself: that is the same as the tree.
            adapt(VP9Tables.size8); adapt(VP9Tables.size16); adapt(VP9Tables.size32)
        }
        for c in [VP9Tables.joints, VP9Tables.signs, VP9Tables.classes, VP9Tables.firsts, VP9Tables.bits, VP9Tables.firstQuarters, VP9Tables.quarters] { adapt(c) }
        if look.hasEighths { adapt(VP9Tables.firstEighths); adapt(VP9Tables.eighths) }
    }

    // MARK: - Blocks

    /// Reads one choice, and counts it.
    @inline(__always) @_lifetime(b: copy b)
    private mutating func choose(_ c: VP9Choice, _ set: Int, _ b: inout LikelyBits) -> Int {
        let v = c.ways == 2 ? b.bit(odds[c.odds &+ set]) : Self.choose(trees.span, c.tree, odds.span, c.odds &+ set &* (c.ways &- 1), &b)
        counts[2880 &+ c.counts &+ set &* c.ways &+ v] &+= 1
        return v
    }
    @inline(__always) @_lifetime(b: copy b)
    private static func choose(_ trees: Span<Int8>, _ tree: Int, _ odds: Span<UInt8>, _ at: Int, _ b: inout LikelyBits) -> Int {
        var i = 0
        repeat { i = Int(trees[tree &+ i &+ b.bit(odds[at &+ i &>> 1])]) } while i > 0
        return 0 &- i
    }

    /// Reads a square, which can be cut into smaller ones.
    /// - Parameter log: How large it is, as a power of 2 from 8 pixels on.
    @_lifetime(b: copy b)
    private mutating func cut(_ x: Int, _ y: Int, _ log: Int, _ b: inout LikelyBits) {
        if x >= look.across || y >= look.down { return }
        let half = (1 << log) >> 1, fitsDown = y + half < look.down, fitsAcross = x + half < look.across
        let set = log * 4 + Int(cutsLeft[y & 7] >> UInt8(log) & 1) * 2 + Int(cutsAbove[x] >> UInt8(log) & 1)
        let c = VP9Tables.cuts, isAlone = look.isAlone, at = isAlone ? set * 3 : c.odds + set * 3
        func odd(_ k: Int) -> UInt8 { isAlone ? cutsAlone[at + k] : odds[at + k] }
        let way: Int
        if fitsDown, fitsAcross { way = isAlone ? Self.choose(trees.span, c.tree, cutsAlone.span, at, &b) : Self.choose(trees.span, c.tree, odds.span, at, &b) }
        else if fitsAcross { way = b.next(odd(1)) ? 3 : 1 } else if fitsDown { way = b.next(odd(2)) ? 3 : 2 } else { way = 3 }
        counts[2880 + c.counts + set * 4 + way] &+= 1
        if log == 0 { block(x, y, 0, 0, way, &b) } else {
            switch way {
            case 0: block(x, y, log, log, 0, &b)
            case 1: block(x, y, log, log - 1, 0, &b); if fitsDown { block(x, y + half, log, log - 1, 0, &b) }
            case 2: block(x, y, log - 1, log, 0, &b); if fitsAcross { block(x + half, y, log - 1, log, 0, &b) }
            default: for k in 0..<4 { cut(x + (k & 1) * half, y + (k >> 1) * half, log - 1, &b) }; return
            }
        }
        // Up to which size what follows was cut.
        let above: UInt8 = 15 << UInt8(way >= 2 ? log : log + 1) & 15, left: UInt8 = 15 << UInt8(way & 1 == 1 ? log : log + 1) & 15
        for i in 0..<1 << log { cutsAbove[x + i] = above; cutsLeft[(y + i) & 7] = left }
    }

    /// Reads a block.
    @_lifetime(b: copy b)
    private mutating func block(_ x: Int, _ y: Int, _ logWide: Int, _ logHigh: Int, _ shape: Int, _ b: inout LikelyBits) {
        let wide = 1 << logWide, high = 1 << logHigh, cols = min(wide, look.across - x), rows = min(high, look.down - y)
        let hasUp = y > 0, hasLeft = x > tile.lowerBound, up = hasUp ? above[x] : .zero, side = hasLeft ? left[y & 7] : .zero
        var o = VP9Block(x: UInt16(x), y: UInt16(y), wide: UInt8(wide), high: UInt8(high), shape: UInt8(shape)), n = Near.zero
        // In which segment it is.
        var segment = 0
        if look.hasSegments {
            func old() -> Int {
                if oldMarks.isEmpty { return 0 }
                var m: UInt8 = 7
                for r in y..<y + rows { for c in x..<x + cols { m = min(m, oldMarks[r * look.across + c]) } }
                return Int(m)
            }
            func new() -> Int {
                let a = b.bit(look.mapOdds[0]), c = b.bit(look.mapOdds[1 + a])
                return (a * 2 + c) * 2 + b.bit(look.mapOdds[3 + a * 2 + c])
            }
            if look.readsMap {
                if look.guessesMap, !look.isAlone, b.next(look.guessOdds[Int(up[5] &+ side[5])]) { n[5] = 1; segment = old() } else { segment = new() }
                for r in y..<y + rows { for c in x..<x + cols { marks[r * look.across + c] = UInt8(segment) } }
            } else if !look.isAlone { segment = old() }
        }
        let own = look.hasSegments ? look.segments[segment] : VP9Look.Segment(), isWhole = shape == 0
        o.isEmpty = own.isEmpty || choose(VP9Tables.skip, Int(up[2] &+ side[2]), &b) == 1
        var isMoved = false
        if !look.isAlone {
            if let from = own.from { isMoved = from != 0 } else {
                let a = up[0] == 0, l = side[0] == 0
                isMoved = choose(VP9Tables.moves, hasUp && hasLeft ? a && l ? 3 : a || l ? 1 : 0 : hasUp || hasLeft ? 2 * ((hasUp ? a : l) ? 1 : 0) : 0, &b) == 1
            }
        }
        // How large its transforms are.
        let most = isWhole ? min(min(logWide, logHigh) + 1, 3) : 0
        if largest == 4, isWhole, !o.isEmpty || !isMoved {
            var a = hasUp && up[2] == 0 ? Int(up[3]) : most, l = hasLeft && side[2] == 0 ? Int(side[3]) : most
            if !hasLeft { l = a }
            if !hasUp { a = l }
            o.size = UInt8(choose(most == 1 ? VP9Tables.size8 : most == 2 ? VP9Tables.size16 : VP9Tables.size32, a + l > most ? 1 : 0, &b))
        } else { o.size = UInt8(min(most, min(largest, 3))) }
        o.colorSize = isWhole ? min(o.size, UInt8(max(min(logWide, logHigh), 0))) : 0
        if isMoved { readMotion(&o, &n, x, y, logWide, logHigh, own, up, side, hasUp, hasLeft, &b) } else {
            readModes(&o, up, side, min(logWide, logHigh), &b)
            n[4] = 3; n[6] = o.modes[2]; n[7] = o.modes[3]
        }
        let isStill = isMoved && o.modes[3] == 2
        o.level = levels[segment * 8 + Int(o.from[0]) * 2 + (isStill ? 1 : 0)]
        // Its numbers.
        if o.isEmpty { clear(x, y, wide, high) } else {
            let first = filled, any = readNumbers(o, segment, isMoved, &b)
            if !any, isMoved, isWhole { o.isEmpty = true; filled = first }
        }
        n[0] = o.from[0]; n[1] = o.from[1]; n[2] = o.isEmpty ? 1 : 0; n[3] = o.size
        for i in 0..<wide { above[x + i] = n }
        n[6] = o.modes[1]
        for i in 0..<high { left[(y + i) & 7] = n }
        if !look.isAlone {
            let m = Travel(motion: o.motion, from: o.from, kind: !isMoved ? 9 : isStill ? 3 : o.modes[3] == 3 ? 1 : 0, parts: Int32(truncatingIfNeeded: o.parts))
            var all = moves.mutableSpan
            for r in 0..<rows { let at = (y &+ r) &* look.across &+ x; for i in at..<at &+ cols { all[i] = m } }
        }
        blocks.append(o)
    }
    /// How a block is filled from what is around it.
    @_lifetime(b: copy b)
    private mutating func readModes(_ o: inout VP9Block, _ up: Near, _ side: Near, _ log: Int, _ b: inout LikelyBits) {
        let isAlone = look.isAlone
        func one(_ above: UInt8, _ left: UInt8, _ b: inout LikelyBits) -> UInt8 {
            if isAlone { return UInt8(Self.choose(trees.span, VP9Tables.modes.tree, modesAlone.span, (Int(above) * 10 + Int(left)) * 9, &b)) }
            return UInt8(choose(VP9Tables.modes, o.shape == 0 ? min(log + 1, 3) : 0, &b))
        }
        // Where nothing is, that counts as an average, which is 0.
        let a = one(up[6], side[6], &b)
        switch o.shape {
        case 0: o.modes = SIMD4(repeating: a)
        case 1: let c = one(a, side[7], &b); o.modes = SIMD4(a, a, c, c)
        case 2: let c = one(up[7], a, &b); o.modes = SIMD4(a, c, a, c)
        default: let c = one(up[7], a, &b), d = one(a, side[7], &b); o.modes = SIMD4(a, c, d, one(c, d, &b))
        }
        let last = Int(o.modes[3])
        o.colorMode = UInt8(isAlone ? Self.choose(trees.span, VP9Tables.modes.tree, colorModesAlone.span, last * 9, &b) : choose(VP9Tables.colorModes, last, &b))
    }

    // MARK: - Motion

    /// Which pictures a block comes from, and from where.
    @_lifetime(b: copy b)
    private mutating func readMotion(_ o: inout VP9Block, _ n: inout Near, _ x: Int, _ y: Int, _ logWide: Int, _ logHigh: Int, _ own: VP9Look.Segment, _ up: Near, _ side: Near, _ hasUp: Bool, _ hasLeft: Bool, _ b: inout LikelyBits) {
        if let from = own.from { o.from = SIMD2(UInt8(from), 0) } else {
            let near = VP9Neighbors(up: hasUp ? up : nil, side: hasLeft ? side : nil)
            if mix == 1 || mix == 2 && choose(VP9Tables.both, near.both(fixed), &b) == 1 {
                let i = Int(look.isTurned[Int(fixed)]), k = choose(VP9Tables.second, near.second(fixed, others, 1 - i), &b)
                o.from[i] = fixed; o.from[1 - i] = others[k]
            } else {
                o.from = SIMD2(choose(VP9Tables.single, near.first() * 2, &b) == 0 ? 1 : UInt8(2 + choose(VP9Tables.single, near.other() * 2 + 1, &b)), 0)
            }
        }
        let count = o.from[1] > 0 ? 2 : 1, places = (logWide == logHigh ? logWide * 3 : logHigh > logWide ? logWide * 3 + 1 : logHigh * 3 + 2) * 16
        var set = 0
        for i in 0..<2 { if let c = cell(x + Int(near[places + i * 2 + 1]), y + Int(near[places + i * 2])) { set += Int(moves[c].kind) } }
        // Both still, one still, neither, one new, both new, one or both from no other picture.
        set = [2, 3, 4, 1, 3, 5, 0, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 6][set]
        var way = own.isEmpty ? 2 : 0
        if !own.isEmpty, o.shape == 0 { way = choose(VP9Tables.ways, set, &b) }
        if look.filter == 4 {
            let a = hasUp && up[0] > 0 ? up[4] : 3, l = hasLeft && side[0] > 0 ? side[4] : 3
            o.filter = UInt8(choose(VP9Tables.filters, Int(a == l ? l : l == 3 ? a : a == 3 ? l : 3), &b))
        } else { o.filter = UInt8(look.filter) }
        n[4] = o.filter
        /// Eighths are only for those that don't go far.
        func rounded(_ m: V) -> V {
            if look.hasEighths, abs(Int(m.x)) < 64, abs(Int(m.y)) < 64 { return m }
            return V(m.x & 1 == 0 ? m.x : m.x > 0 ? m.x - 1 : m.x + 1, m.y & 1 == 0 ? m.y : m.y > 0 ? m.y - 1 : m.y + 1)
        }
        if o.shape == 0 {
            var m = InlineArray<2, V>(repeating: .zero)
            if way != 2 { for k in 0..<count { m[k] = rounded(find(x, y, logWide, logHigh, places, o.from[k], isSecond: way == 1, -1)) } }
            if way == 3 { for k in 0..<count { m[k] = m[k] &+ readChange(m[k], &b) } }
            o.motion = SIMD4(lowHalf: m[0], highHalf: m[1])
            o.modes = SIMD4(repeating: UInt8(way))
            return
        }
        var quarters = InlineArray<4, SIMD4<Int16>>(repeating: .zero), best: InlineArray<2, V>?
        for i in 0..<4 {
            if o.shape == 1 && i & 1 == 1 || o.shape == 2 && i > 1 { quarters[i] = quarters[o.shape == 1 ? i - 1 : i - 2]; continue }
            way = own.isEmpty ? 2 : choose(VP9Tables.ways, set, &b)
            var m = InlineArray<2, V>(repeating: .zero)
            for k in 0..<count {
                func quarter(_ i: Int) -> V { k == 0 ? quarters[i].lowHalf : quarters[i].highHalf }
                switch way {
                case 0: m[k] = i == 0 ? find(x, y, 0, 0, places, o.from[k], isSecond: false, 0) : quarter(i == 3 ? 2 : 0)
                case 1:
                    if i == 0 { m[k] = find(x, y, 0, 0, places, o.from[k], isSecond: true, 0); break }
                    // The first that is different from the nearest one.
                    let nearest = quarter(i == 3 ? 2 : 0)
                    if i == 3, quarter(1) != nearest { m[k] = quarter(1); break }
                    if i == 3, quarter(0) != nearest { m[k] = quarter(0); break }
                    let (a, c) = findBoth(x, y, 0, 0, places, o.from[k], isShort: false, i)
                    m[k] = a != nearest ? a : c != nearest ? c : .zero
                case 3:
                    if best == nil {
                        var all = InlineArray<2, V>(repeating: .zero)
                        for k in 0..<count { all[k] = rounded(find(x, y, 0, 0, places, o.from[k], isSecond: false, -1)) }
                        best = all
                    }
                    m[k] = best![k] &+ readChange(best![k], &b)
                default: break
                }
            }
            quarters[i] = SIMD4(lowHalf: m[0], highHalf: m[1])
        }
        o.modes = SIMD4(repeating: UInt8(way)); o.motion = quarters[3]; o.parts = motions.count
        for i in 0..<4 { motions.append(quarters[i]) }
    }
    /// The place of a block in the lists, if it is in the same tile.
    @inline(__always) private func cell(_ x: Int, _ y: Int) -> Int? { y < 0 || y >= look.down || x < tile.lowerBound || x >= tile.upperBound ? nil : y &* look.across &+ x }
    private mutating func find(_ x: Int, _ y: Int, _ logWide: Int, _ logHigh: Int, _ places: Int, _ from: UInt8, isSecond: Bool, _ part: Int) -> V {
        let (a, b) = findBoth(x, y, logWide, logHigh, places, from, isShort: !isSecond, part)
        return isSecond ? b : a
    }
    /// The motion that is most likely, from blocks nearby and from the picture before, and the next one.
    ///
    /// Nothing changes here. But what only reads is given a copy of all this, which is large.
    /// - Parameters:
    ///   - isShort: Whether only the first is wanted.
    ///   - part: The quarter of a block that is cut, or -1.
    private mutating func findBoth(_ x: Int, _ y: Int, _ logWide: Int, _ logHigh: Int, _ places: Int, _ from: UInt8, isShort: Bool, _ part: Int) -> (V, V) {
        var found = Found(isShort: isShort)
        search(&found, x, y, places, from, part)
        // Not farther outside of the picture than this.
        let low = SIMD2<Int32>(Int32(-x * 64 - 128), Int32(-y * 64 - 128)), high = SIMD2<Int32>(Int32((look.across - 1 << logWide - x) * 64 + 128), Int32((look.down - 1 << logHigh - y) * 64 + 128))
        func limited(_ m: V) -> V { V(Int16(truncatingIfNeeded: min(max(Int32(m.x), low.x), high.x)), Int16(truncatingIfNeeded: min(max(Int32(m.y), low.y), high.y))) }
        return (limited(found.first), limited(found.second))
    }
    /// The first two that are different, or only the first.
    private struct Found {
        let isShort: Bool
        var first = V.zero, second = V.zero, isAny = false
        /// Returns whether that is enough.
        @inline(__always) mutating func add(_ m: V) -> Bool {
            if !isAny { first = m; isAny = true; return isShort }
            if m == first { return false }
            second = m
            return true
        }
    }
    @inline(__always) private func turned(_ m: V, _ a: UInt8, _ b: UInt8) -> V { look.isTurned[Int(a)] != look.isTurned[Int(b)] ? .zero &- m : m }
    /// What came from other pictures than one.
    @inline(__always) private mutating func addOther(_ found: inout Found, _ m: Travel, _ from: UInt8) -> Bool {
        if m.from[0] == 0 { return false }
        if m.from[0] != from, found.add(turned(m.motion.lowHalf, m.from[0], from)) { return true }
        return m.from[1] > 0 && m.from[1] != from && m.motion.highHalf != m.motion.lowHalf && found.add(turned(m.motion.highHalf, m.from[1], from))
    }
    private mutating func search(_ found: inout Found, _ x: Int, _ y: Int, _ places: Int, _ from: UInt8, _ part: Int) {
        let near = near
        var isAny = false
        for i in 0..<8 {
            let dy = Int(near[places &+ i &* 2]), dx = Int(near[places &+ i &* 2 &+ 1])
            guard let c = cell(x &+ dx, y &+ dy) else { continue }
            isAny = true
            let t = moves[c], isFirst = t.from[0] == from
            if !isFirst, t.from[1] != from { continue }
            var m = t.motion
            // The quarter that touches this one.
            if part >= 0, i < 2, t.parts >= 0 { m = motions[Int(t.parts) &+ (dx == 0 ? 2 &+ part & 1 : 1 &+ (part &>> 1) &* 2)] }
            if found.add(isFirst ? m.lowHalf : m.highHalf) { return }
        }
        let old = oldMoves.isEmpty ? Travel() : oldMoves[y &* look.across &+ x]
        if old.from[0] == from { if found.add(old.motion.lowHalf) { return } } else if old.from[1] == from { if found.add(old.motion.highHalf) { return } }
        if isAny {
            for i in 0..<8 { if let c = cell(x &+ Int(near[places &+ i &* 2 &+ 1]), y &+ Int(near[places &+ i &* 2])), addOther(&found, moves[c], from) { return } }
        }
        _ = addOther(&found, old, from)
    }
    /// How motion differs from what was likely.
    @_lifetime(b: copy b)
    private mutating func readChange(_ likely: V, _ b: inout LikelyBits) -> V {
        let hasEighths = look.hasEighths && abs(Int(likely.x)) < 64 && abs(Int(likely.y)) < 64, joint = choose(VP9Tables.joints, 0, &b)
        func one(_ k: Int, _ b: inout LikelyBits) -> Int16 {
            let isNegative = choose(VP9Tables.signs, k, &b) == 1, size = choose(VP9Tables.classes, k, &b)
            var d = 0, m = 0
            let quarters: Int, eighth: Int
            if size == 0 {
                d = choose(VP9Tables.firsts, k, &b)
                quarters = choose(VP9Tables.firstQuarters, k * 2 + d, &b)
                eighth = hasEighths ? b.bit(odds[VP9Tables.firstEighths.odds + k]) : 1
                counts[2880 + VP9Tables.firstEighths.counts + k * 2 + eighth] &+= 1
            } else {
                for i in 0..<size { d |= choose(VP9Tables.bits, k * 10 + i, &b) << i }
                m = 2 << (size + 2)
                quarters = choose(VP9Tables.quarters, k, &b)
                eighth = hasEighths ? b.bit(odds[VP9Tables.eighths.odds + k]) : 1
                counts[2880 + VP9Tables.eighths.counts + k * 2 + eighth] &+= 1
            }
            m += (d << 3 | quarters << 1 | eighth) + 1
            return Int16(truncatingIfNeeded: isNegative ? -m : m)
        }
        let down = joint >= 2 ? one(0, &b) : 0
        return V(joint & 1 == 1 ? one(1, &b) : 0, down)
    }

    // MARK: - Numbers

    /// Says that a block has none.
    private mutating func clear(_ x: Int, _ y: Int, _ wide: Int, _ high: Int) {
        for i in 0..<2 * wide { someAbove[2 * x + i] = 0 }
        for i in 0..<2 * high { someLeft[2 * (y & 7) + i] = 0 }
        for p in 1..<3 {
            for i in 0..<wide { someAbove[p * colorAt + x + i] = 0 }
            for i in 0..<high { someLeft[p * 24 + y & 7 + i] = 0 }
        }
    }
    /// Reads the numbers of all transforms of a block. Returns whether there are any.
    @_lifetime(b: copy b)
    private mutating func readNumbers(_ o: VP9Block, _ segment: Int, _ isMoved: Bool, _ b: inout LikelyBits) -> Bool {
        var any = false
        let x = Int(o.x), y = Int(o.y), extra = look.bits == 8 ? 14 : look.bits == 10 ? 16 : 18
        for plane in 0..<3 {
            let half = plane > 0 ? 1 : 0, size = Int(plane > 0 ? o.colorSize : o.size), n = 1 << size, unit = 2 - half
            let px = unit * x, py = unit * (y & 7), endX = unit * look.across, endY = unit * (look.down - y & ~7)
            let w = min(unit * Int(o.wide), endX - px), h = min(unit * Int(o.high), endY - py)
            let step = plane > 0 ? steps[segment].highHalf : steps[segment].lowHalf, base = ((size * 2 + half) * 2 + (isMoved ? 1 : 0)) * 144
            // As many bytes as there are blocks of 4.
            let mask: UInt64 = size == 3 ? .max : 1 << UInt64(8 * n) - 1
            for ty in stride(from: 0, to: h, by: n) {
                for tx in stride(from: 0, to: w, by: n) {
                    if filled + 1100 > numbers.count { numbers += [UInt32](repeating: 0, count: numbers.count) }
                    let atX = plane * colorAt + px + tx, atY = plane * 24 + py + ty
                    let oldA = someAbove.span.bytes.load(fromByteOffset: atX, as: UInt64.self), oldL = someLeft.span.bytes.load(fromByteOffset: atY, as: UInt64.self)
                    let near = (oldA & mask != 0 ? 1 : 0) + (oldL & mask != 0 ? 1 : 0)
                    // Blocks that are filled from around them have their numbers in an order that suits the direction.
                    var order = size
                    if !isMoved, plane == 0, size < 3, !look.isLossless { order = VP9Reader.order(size, o.modes[o.shape == 0 ? 0 : ty * 2 + tx]) }
                    let places = orders[order]
                    let (end, count) = b.numbers(odds.span.bytes, base, near, places.span, large.span, step, size == 3 ? 1 : 0, extra, &counts, &numbers, filled + 1, &seen)
                    numbers[filled] = UInt32(count)
                    filled += 1 + count
                    if end > 0 { any = true }
                    // What is outside of the picture has none.
                    let some: UInt64 = end > 0 ? 0x0101010101010101 & mask : 0, inX = endX - px - tx, inY = endY - py - ty
                    var up = someAbove.mutableSpan, side = someLeft.mutableSpan
                    Self.put(oldA & ~mask | (inX >= 8 ? some : some & (1 << UInt64(8 * inX) - 1)), &up, atX)
                    Self.put(oldL & ~mask | (inY >= 8 ? some : some & (1 << UInt64(8 * inY) - 1)), &side, atY)
                }
            }
        }
        return any
    }
    @inline(__always) private static func put(_ v: UInt64, _ to: inout MutableSpan<UInt8>, _ at: Int) {
        var m = to.mutableBytes
        m.storeBytes(of: v, toByteOffset: at, as: UInt64.self)
    }
    /// Which transforms go with a way to fill a block: whether those down and across aren't the usual ones.
    static func turns(_ mode: UInt8) -> (down: Bool, across: Bool) {
        switch mode { case 1, 5, 8: (true, false); case 2, 6, 7: (false, true); case 4, 9: (true, true); default: (false, false) }
    }
    private static func order(_ size: Int, _ mode: UInt8) -> Int {
        switch turns(mode) { case (true, false): 4 + size; case (false, true): 7 + size; default: size }
    }
}

/// What the blocks above and to the left say about where a block comes from.
struct VP9Neighbors {
    typealias Near = VP9Reader.Near
    let up: Near?, side: Near?

    @inline(__always) private static func isAlone(_ n: Near) -> Bool { n[1] == 0 }
    @inline(__always) private static func has(_ n: Near, _ from: UInt8) -> Bool { n[0] == from || n[1] == from }

    /// For whether it comes from two.
    func both(_ fixed: UInt8) -> Int {
        guard let up, let side else {
            guard let n = up ?? side else { return 1 }
            return Self.isAlone(n) ? n[0] == fixed ? 1 : 0 : 3
        }
        switch (Self.isAlone(up), Self.isAlone(side)) {
        case (true, true): return (up[0] == fixed) != (side[0] == fixed) ? 1 : 0
        case (true, false): return up[0] == fixed || up[0] == 0 ? 3 : 2
        case (false, true): return side[0] == fixed || side[0] == 0 ? 3 : 2
        default: return 4
        }
    }
    /// For which one the second is.
    /// - Parameter i: Which of the two that is.
    func second(_ fixed: UInt8, _ others: SIMD2<UInt8>, _ i: Int) -> Int {
        func one(_ n: Near) -> UInt8 { Self.isAlone(n) ? n[0] : n[i] }
        guard let up, let side else {
            guard let n = up ?? side, n[0] > 0 else { return 2 }
            return one(n) == others[1] ? 0 : Self.isAlone(n) ? 3 : 4
        }
        if up[0] == 0 || side[0] == 0 {
            if up[0] == 0, side[0] == 0 { return 2 }
            return one(up[0] == 0 ? side : up) == others[1] ? 1 : 3
        }
        let a = one(up), l = one(side), a1 = Self.isAlone(up), l1 = Self.isAlone(side)
        if a == l, others[1] == a { return 0 }
        if a1, l1 { return a == fixed && l == others[0] || l == fixed && a == others[0] ? 4 : a == l ? 3 : 1 }
        if a1 || l1 {
            let c = l1 ? a : l, s = a1 ? a : l
            return c == others[1] && s != others[1] ? 1 : s == others[1] && c != others[1] ? 2 : 4
        }
        return a == l ? 4 : 2
    }
    /// For whether it is the last picture, if there is only one.
    func first() -> Int {
        func one(_ n: Near) -> Int { n[0] == 0 ? 2 : Self.isAlone(n) ? n[0] == 1 ? 4 : 0 : Self.has(n, 1) ? 2 : 1 }
        guard let up, let side else { return (up ?? side).map(one) ?? 2 }
        if up[0] == 0 { return one(side) }
        if side[0] == 0 { return one(up) }
        switch (Self.isAlone(up), Self.isAlone(side)) {
        case (true, true): return (up[0] == 1 ? 2 : 0) + (side[0] == 1 ? 2 : 0)
        case (false, false): return Self.has(up, 1) || Self.has(side, 1) ? 2 : 1
        case (true, false): return (up[0] == 1 ? 3 : 0) + (Self.has(side, 1) ? 1 : 0)
        case (false, true): return (side[0] == 1 ? 3 : 0) + (Self.has(up, 1) ? 1 : 0)
        }
    }
    /// For whether it is the golden one or the alternate one.
    func other() -> Int {
        guard let up, let side else {
            guard let n = up ?? side, n[0] > 0, !(Self.isAlone(n) && n[0] == 1) else { return 2 }
            return Self.isAlone(n) ? n[0] == 2 ? 4 : 0 : Self.has(n, 2) ? 3 : 0
        }
        if up[0] == 0 || side[0] == 0 {
            let n = up[0] == 0 ? side : up
            if n[0] == 0 { return 2 }
            return Self.isAlone(n) ? n[0] == 1 ? 3 : n[0] == 2 ? 4 : 0 : Self.has(n, 2) ? 3 : 1
        }
        func mixed(_ s: Near, _ c: Near) -> Int { let g = Self.has(c, 2) ? 1 : 0; return s[0] == 2 ? 3 + g : s[0] == 3 ? g : 1 + 2 * g }
        switch (Self.isAlone(up), Self.isAlone(side)) {
        case (true, true):
            if up[0] == 1, side[0] == 1 { return 3 }
            if up[0] == 1 { return side[0] == 2 ? 4 : 0 }
            if side[0] == 1 { return up[0] == 2 ? 4 : 0 }
            return (up[0] == 2 ? 2 : 0) + (side[0] == 2 ? 2 : 0)
        case (false, false): return up[0] == side[0] && up[1] == side[1] ? Self.has(up, 2) ? 3 : 0 : 2
        case (true, false): return mixed(up, side)
        case (false, true): return mixed(side, up)
        }
    }
}

extension LikelyBits {
    /// Reads the numbers of a transform. Returns up to where there are any, and how many aren't 0.
    /// - Parameters:
    ///   - base: Where the odds of this kind are.
    ///   - near: How many of the blocks above and to the left have any.
    ///   - order: What `VP9Tables.steps` has.
    ///   - down: By how many bits they are made smaller.
    ///   - extra: How many bits the largest ones have.
    @_lifetime(self: copy self)
    mutating func numbers(_ odds: RawSpan, _ base: Int, _ near: Int, _ order: Span<UInt64>, _ large: Span<UInt8>, _ steps: SIMD2<Int32>, _ down: Int, _ extra: Int, _ counts: inout VP9Reader.Counts, _ out: inout [UInt32], _ to: Int, _ seen: inout InlineArray<1024, UInt8>) -> (Int, Int) {
        // A copy, which stays in registers.
        var b = self
        defer { at = b.at; value = b.value; range = b.range; count = b.count }
        var counts = counts.mutableSpan, out = out.mutableSpan, seen = seen.mutableSpan
        var c = 0, n = to, i = base &+ near &* 4, p = UInt64(odds.load(fromByteOffset: i, as: UInt32.self, .littleEndian)), e = order[0], step = Int(steps.x)
        let most = order.count
        while true {
            if b.count < 32 { b.fill() }
            counts[2304 &+ (i &>> 2)] &+= 1
            var s = b.split(p & 255)
            if b.isAbove(s) { b.takeUpper(s) } else { b.takeLower(s); counts[i &+ 3] &+= 1; break }
            while true {
                s = b.split(p &>> 8 & 255)
                if b.isAbove(s) { b.takeUpper(s); break }
                b.takeLower(s)
                counts[i] &+= 1
                seen[Int(truncatingIfNeeded: e & 1023)] = 0
                c &+= 1; step = Int(steps.y)
                if c == most { return (c, n &- to) }
                e = order[c]
                i = Self.place(base, e, seen.span)
                p = UInt64(odds.load(fromByteOffset: i, as: UInt32.self, .littleEndian))
                if b.count < 32 { b.fill() }
            }
            let here = Int(truncatingIfNeeded: e & 1023)
            s = b.split(p &>> 16 & 255)
            var v = 1
            if b.isAbove(s) {
                b.takeUpper(s)
                counts[i &+ 2] &+= 1
                if b.count < 32 { b.fill() }
                let l = Int(truncatingIfNeeded: p &>> 16 & 255) &* 8
                if !b.ready(UInt64(large[l])) {
                    v = !b.ready(UInt64(large[l &+ 1])) ? 2 : b.ready(UInt64(large[l &+ 2])) ? 4 : 3
                    seen[here] = v == 2 ? 2 : 3
                } else if !b.ready(UInt64(large[l &+ 3])) {
                    seen[here] = 4
                    v = !b.ready(UInt64(large[l &+ 4])) ? 5 &+ b.few([159]) : 7 &+ b.few([165, 145])
                } else {
                    seen[here] = 5
                    if !b.ready(UInt64(large[l &+ 5])) { v = !b.ready(UInt64(large[l &+ 6])) ? 11 &+ b.few([173, 148, 140]) : 19 &+ b.few([176, 155, 140, 135]) }
                    else if !b.next(large[l &+ 7]) { v = 35 &+ b.few([180, 157, 141, 134, 130]) } else { v = 67 &+ b.many(extra) }
                }
                if b.count < 32 { b.fill() }
            } else {
                b.takeLower(s)
                counts[i &+ 1] &+= 1
                seen[here] = 1
            }
            let signed = b.signed(Int32(truncatingIfNeeded: (v &* step) &>> down))
            out[n] = UInt32(bitPattern: signed) &<< 10 | UInt32(truncatingIfNeeded: here)
            n &+= 1; c &+= 1; step = Int(steps.y)
            if c == most { break }
            e = order[c]
            i = Self.place(base, e, seen.span)
            p = UInt64(odds.load(fromByteOffset: i, as: UInt32.self, .littleEndian))
        }
        return (c, n &- to)
    }
    /// Where the odds are for a place, after what was read next to it.
    @inline(__always) private static func place(_ base: Int, _ e: UInt64, _ seen: borrowing Span<UInt8>) -> Int {
        base &+ Int(truncatingIfNeeded: e &>> 32) &+ (1 &+ Int(seen[Int(truncatingIfNeeded: e &>> 10 & 1023)]) &+ Int(seen[Int(truncatingIfNeeded: e &>> 20 & 1023)])) &>> 1 &* 4
    }
    /// Bits of which each has its own odds.
    @inline(__always) @_lifetime(self: copy self)
    private mutating func few<let n: Int>(_ odds: InlineArray<n, UInt8>) -> Int { var v = 0; for i in 0..<n { v = v &<< 1 | bit(odds[i]) }; return v }
    @inline(never) @_lifetime(self: copy self)
    private mutating func many(_ n: Int) -> Int {
        let odds: InlineArray<18, UInt8> = [255, 255, 255, 255, 254, 254, 254, 252, 249, 243, 230, 196, 177, 153, 140, 133, 130, 129]
        var v = 0
        for i in 18 - n..<18 { v = v &<< 1 | bit(odds[i]) }
        return v
    }
}
