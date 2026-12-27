// Film/HEVCHeaders.swift
// What a film of ITU-T H.265, its pictures and their parts say about themselves.

import MediaBits

/// Which pictures around one it is made from: how much earlier or later they are shown, the nearest first, and whether this one needs
/// them or only later ones.
struct HEVCNear: Equatable {
    struct Step: Equatable { var order: Int, isUsed: Bool }
    var before: [Step] = [], after: [Step] = []
    var count: Int { before.count + after.count }

    init() {}
    /// - Parameters:
    ///   - number: Which one it is. The last is that of a picture itself.
    ///   - all: Those of the film so far.
    init(_ b: inout FilmBits, _ number: Int, _ all: [HEVCNear], isLast: Bool) throws(MediaError) {
        if number > 0, b.flag() {
            // What is different from another one.
            let back = isLast ? b.number() + 1 : 1
            guard back <= number else { throw .damaged }
            let other = all[number - back], isMinus = b.flag(), d = (b.number() + 1) * (isMinus ? -1 : 1), n = other.before.count, m = other.after.count
            var used = [Bool](repeating: false, count: n + m + 1), kept = [Bool](repeating: true, count: n + m + 1)
            for i in 0...n + m { used[i] = b.flag(); if !used[i] { kept[i] = b.flag() } }
            func add(_ i: Int, _ step: Int, _ list: inout [Step], isBefore: Bool) { if kept[i], isBefore ? step < 0 : step > 0 { list.append(Step(order: step, isUsed: used[i])) } }
            for i in (0..<m).reversed() { add(n + i, other.after[i].order + d, &before, isBefore: true) }
            add(n + m, d, &before, isBefore: true)
            for i in 0..<n { add(i, other.before[i].order + d, &before, isBefore: true) }
            for i in (0..<n).reversed() { add(i, other.before[i].order + d, &after, isBefore: false) }
            add(n + m, d, &after, isBefore: false)
            for i in 0..<m { add(n + i, other.after[i].order + d, &after, isBefore: false) }
        } else {
            let n = b.number(), m = b.number()
            guard n + m <= 16 else { throw .damaged }
            var at = 0
            for _ in 0..<n { at -= b.number() + 1; before.append(Step(order: at, isUsed: b.flag())) }
            at = 0
            for _ in 0..<m { at += b.number() + 1; after.append(Step(order: at, isUsed: b.flag())) }
        }
        guard count <= 16, !b.isShort else { throw .damaged }
    }
}

/// What frequencies are multiplied with, for four sizes and six kinds of blocks each.
struct HEVCMatrices {
    /// From the smallest size on, for each kind all rows. The large ones have 8 by 8 numbers, and their first one on its own.
    var small: [[UInt8]], eight: [[[UInt8]]], first: [[Int]]

    /// The order in which numbers of a square come: along its diagonals, from below.
    static func diagonal(_ n: Int) -> [(x: Int, y: Int)] {
        var all: [(x: Int, y: Int)] = []
        for s in 0..<2 * n - 1 { for x in 0...s where x < n && s - x < n { all.append((x, s - x)) } }
        return all
    }
    init() {
        small = [[UInt8]](repeating: [UInt8](repeating: 16, count: 16), count: 6)
        let six = (0..<6).map { HEVCTables.matrices[$0 / 3] }
        eight = [six, six, six]; first = [[Int]](repeating: [Int](repeating: 16, count: 6), count: 3)
    }
    init(_ b: inout FilmBits) throws(MediaError) {
        self.init()
        let usual = HEVCMatrices(), order4 = Self.diagonal(4), order8 = Self.diagonal(8)
        for size in 0..<4 {
            for kind in stride(from: 0, to: 6, by: size == 3 ? 3 : 1) {
                if !b.flag() {
                    let back = b.number() * (size == 3 ? 3 : 1)
                    guard back <= kind else { throw .damaged }
                    if size == 0 { small[kind] = back == 0 ? usual.small[kind] : small[kind - back] }
                    else { eight[size - 1][kind] = back == 0 ? usual.eight[0][kind] : eight[size - 1][kind - back]; first[size - 1][kind] = back == 0 ? 16 : first[size - 1][kind - back] }
                    continue
                }
                var next = 8
                if size > 1 { next = b.signedNumber() + 8; first[size - 1][kind] = next }
                for i in 0..<(size == 0 ? 16 : 64) {
                    next = (next + b.signedNumber() + 256) & 255
                    if size == 0 { small[kind][order4[i].y * 4 + order4[i].x] = UInt8(next) } else { eight[size - 1][kind][order8[i].y * 8 + order8[i].x] = UInt8(next) }
                }
                if size == 1 { first[0][kind] = Int(eight[0][kind][0]) }
            }
        }
        guard !b.isShort else { throw .damaged }
    }
    /// What a frequency is multiplied with.
    func factor(_ log: Int, _ kind: Int, _ x: Int, _ y: Int) -> Int {
        if log == 2 { return Int(small[kind][y * 4 + x]) }
        if log > 3, x | y == 0 { return first[log - 3][kind] }
        return Int(eight[log - 3][kind][(y >> (log - 3)) * 8 + x >> (log - 3)])
    }
}

/// What all of a film has in common.
struct HEVCFilm {
    var number = 0, colorKind = 1, width = 0, height = 0, crop = (left: 0, right: 0, top: 0, bottom: 0)
    var bits = 8, colorBits = 8, orderBits = 8, room = 1, delay = 0
    /// How large blocks are, as powers of 2: those that are cut, the smallest of them, and the largest and smallest whose frequencies are sent.
    var tree = 4, block = 3, wave = 5, smallWave = 2, movedDepth = 0, guessedDepth = 0
    var hasMatrices = false, matrices: HEVCMatrices?, hasOdd = false, hasSoft = false
    var hasPlain = false, plainBits = 8, plainColorBits = 8, plainLog = 3, largePlain = 3, isPlainKept = false
    var near: [HEVCNear] = [], hasFar = false, far: [(order: Int, isUsed: Bool)] = []
    var hasMotion = false, isStrong = false, hasMore = false
    var colors = PictureColors()
    var layout: PictureLayout { PictureLayout(width: width, height: height, border: 80, room: 40) }
    var wide: Int { (width + 1 << tree - 1) >> tree }
    var high: Int { (height + 1 << tree - 1) >> tree }

    init(_ d: [UInt8]) throws(MediaError) {
        var b = FilmBits(d)
        b.skip(4)
        let layers = b.take(3)
        b.skip(1)
        hasMore = b.take(8) & 31 > 3
        Self.skipProfile(&b, layers)
        number = b.number(); colorKind = b.number()
        guard number < 16, colorKind < 2 else { throw .unsupported }
        width = b.number(); height = b.number()
        // How much is left out at the edges, in steps of the colours.
        let unit = colorKind > 0 ? 2 : 1
        if b.flag() { crop = (b.number() &* unit, b.number() &* unit, b.number() &* unit, b.number() &* unit) }
        bits = b.number() + 8; colorBits = b.number() + 8; orderBits = b.number() + 4
        guard bits < 11, colorBits < 11 else { throw .unsupported }
        for _ in (b.flag() ? 0 : layers)...layers { room = b.number() + 1; delay = b.number(); _ = b.number() }
        block = b.number() + 3; tree = block + b.number(); smallWave = b.number() + 2; wave = smallWave + b.number()
        movedDepth = b.number(); guessedDepth = b.number()
        guard !b.isShort, orderBits < 17, block < 7, 4...6 ~= tree, smallWave < block, wave <= min(tree, 5), 1...16384 ~= width, 1...16384 ~= height, width & (1 << block - 1) == 0, height & (1 << block - 1) == 0 else { throw .damaged }
        hasMatrices = b.flag()
        if hasMatrices { matrices = b.flag() ? try HEVCMatrices(&b) : HEVCMatrices() }
        hasOdd = b.flag(); hasSoft = b.flag(); hasPlain = b.flag()
        if hasPlain { plainBits = b.take(4) + 1; plainColorBits = b.take(4) + 1; plainLog = b.number() + 3; largePlain = plainLog + b.number(); isPlainKept = b.flag() }
        let n = b.number()
        guard n <= 64, plainBits <= bits, plainColorBits <= colorBits, largePlain <= min(tree, 5) else { throw .damaged }
        for i in 0..<n { near.append(try HEVCNear(&b, i, near, isLast: false)) }
        hasFar = b.flag()
        if hasFar { for _ in 0..<min(b.number(), 32) { far.append((b.take(orderBits), b.flag())) } }
        hasMotion = b.flag(); isStrong = b.flag()
        if b.flag() { readUse(&b, layers) }
        // Whatever came after the standard's first edition needs more than there is here.
        if hasMore, b.flag(), b.take(8) >> 7 == 1, b.take(9) != 0 { throw .unsupported }
        guard !b.isShort, min(crop.left, crop.right, crop.top, crop.bottom) >= 0, max(crop.left, crop.right, crop.top, crop.bottom) < 1 << 20, crop.left + crop.right < width, crop.top + crop.bottom < height else { throw .damaged }
    }
    private static func skipProfile(_ b: inout FilmBits, _ layers: Int) {
        b.skip(88)
        var all: [(Bool, Bool)] = []
        for _ in 0..<layers { all.append((b.flag(), b.flag())) }
        if layers > 0 { b.skip(2 * (8 - layers)) }
        for (hasProfile, hasLevel) in all { b.skip((hasProfile ? 88 : 0) + (hasLevel ? 8 : 0)) }
    }
    private mutating func readUse(_ b: inout FilmBits, _ layers: Int) {
        if b.flag(), b.take(8) == 255 { b.skip(32) }
        if b.flag() { b.skip(1) }
        if b.flag() {
            b.skip(3); colors.isFull = b.flag()
            if b.flag() { colors.primaries = b.take(8); colors.transfer = b.take(8); colors.matrix = b.take(8) }
        }
        if b.flag() { _ = b.number(); _ = b.number() }
        b.skip(3)
        if b.flag() { for _ in 0..<4 { _ = b.number() } }
        if b.flag() {
            b.skip(64)
            if b.flag() { _ = b.number() }
            if b.flag() { Self.skipBuffer(&b, layers) }
        }
        if b.flag() { b.skip(3); for _ in 0..<5 { _ = b.number() } }
    }
    private static func skipBuffer(_ b: inout FilmBits, _ layers: Int) {
        let kinds = (b.flag() ? 1 : 0) + (b.flag() ? 1 : 0)
        var hasParts = false
        if kinds > 0 {
            hasParts = b.flag()
            b.skip((hasParts ? 19 : 0) + 8 + (hasParts ? 4 : 0) + 15)
        }
        for _ in 0...layers {
            var count = 1, isFixed = b.flag(), isLow = false
            if !isFixed { isFixed = b.flag() }
            if isFixed { _ = b.number() } else { isLow = b.flag() }
            if !isLow { count = b.number() + 1 }
            for _ in 0..<kinds * min(count, 32) { _ = b.number(); _ = b.number(); if hasParts { _ = b.number(); _ = b.number() }; b.skip(1) }
        }
    }
}

/// What some pictures have in common.
struct HEVCLook {
    var number = 0, film = 0, canContinue = false, hasShown = false, spare = 0, hidesSigns = false, hasStart = false, counts = SIMD2(1, 1)
    var scale = 26, isIntraAlone = false, canBeDirect = false, hasScales = false, scaleDepth = 0, colorOffsets = SIMD2(0, 0), hasColorOffsets = false
    var isWeighted = false, isBothWeighted = false, canBypass = false, hasTiles = false, isRowByRow = false
    /// Where columns and rows of tiles begin, in the largest blocks, and where the last ones end. Without any the picture is one.
    var columns: [Int] = [], rows: [Int] = [], isEven = true, joinsTiles = true, joinsParts = false
    var canChangeSmoothing = false, isSharp = false, beta = 0, limit = 0
    var matrices: HEVCMatrices?, canChangeLists = false, mergeLog = 2, hasMore = false
    /// Whether it needs more than the standard's first edition had, if its film is of a later one.
    var needsMore = false

    init(_ d: [UInt8]) throws(MediaError) {
        var b = FilmBits(d)
        number = b.number(); film = b.number()
        guard number < 64, film < 16 else { throw .damaged }
        canContinue = b.flag(); hasShown = b.flag(); spare = b.take(3); hidesSigns = b.flag(); hasStart = b.flag()
        counts = SIMD2(b.number() + 1, b.number() + 1); scale = 26 + b.signedNumber(); isIntraAlone = b.flag(); canBeDirect = b.flag()
        hasScales = b.flag()
        if hasScales { scaleDepth = b.number() }
        colorOffsets = SIMD2(b.signedNumber(), b.signedNumber()); hasColorOffsets = b.flag()
        isWeighted = b.flag(); isBothWeighted = b.flag(); canBypass = b.flag(); hasTiles = b.flag(); isRowByRow = b.flag()
        if hasTiles {
            let c = b.number() + 1, r = b.number() + 1
            guard c <= 64, r <= 64 else { throw .damaged }
            isEven = b.flag()
            if isEven { columns = [Int](repeating: 0, count: c + 1); rows = [Int](repeating: 0, count: r + 1) } else {
                columns = [0]; rows = [0]
                for _ in 1..<c { columns.append(columns.last! + b.number() + 1) }
                for _ in 1..<r { rows.append(rows.last! + b.number() + 1) }
            }
            joinsTiles = b.flag()
        }
        joinsParts = b.flag()
        if b.flag() {
            canChangeSmoothing = b.flag(); isSharp = b.flag()
            if !isSharp { beta = b.signedNumber() * 2; limit = b.signedNumber() * 2 }
        }
        if b.flag() { matrices = try HEVCMatrices(&b) }
        canChangeLists = b.flag(); mergeLog = b.number() + 2; hasMore = b.flag()
        if b.flag() {
            let more = b.take(8)
            if more >> 7 == 1 { needsMore = canBeDirect && b.number() != 0 || b.take(2) != 0 || b.number() != 0 || b.number() != 0 }
        }
        guard !b.isShort, counts[0] < 17, counts[1] < 17, scaleDepth < 4 else { throw .damaged }
    }
    /// The places of tiles in a picture of a size.
    func tiles(_ wide: Int, _ high: Int) throws(MediaError) -> (columns: [Int], rows: [Int]) {
        if !hasTiles { return ([0, wide], [0, high]) }
        if isEven { let c = columns.count - 1, r = rows.count - 1; return ((0...c).map { $0 * wide / c }, (0...r).map { $0 * high / r }) }
        guard columns.last! < wide, rows.last! < high else { throw .damaged }
        return (columns + [wide], rows + [high])
    }
}

/// What a part of a picture says before its blocks.
struct HEVCPart {
    var kind = PartKind.whole, look = 0, isFirst = false, dropsKept = false, isContinued = false
    /// Where it begins, and where the one began that it continues.
    var start = 0, first = 0
    var isShown = true, orderLow = 0, near = HEVCNear(), far: [(order: Int, isUsed: Bool, isWhole: Bool)] = []
    var hasMotion = false, hasSoftBright = false, hasSoftColor = false, counts = SIMD2(0, 0), changes: [[Int]] = [[], []]
    var hasNoSecondChange = false, isOtherStart = false, isMotionFromFirst = true, motionPlace = 0
    var brightShift = 0, colorShift = 0, weights: [[Weights]] = [[], []], merges = 5
    var scale = 0, colorOffsets = SIMD2(0, 0), isSharp = false, beta = 0, limit = 0, joins = false

    /// - Parameters:
    ///   - type: The kind of unit.
    ///   - last: The part before this one, of which it may be a continuation.
    init(_ b: inout FilmBits, _ type: Int, _ films: [HEVCFilm?], _ looks: [HEVCLook?], _ last: HEVCPart?) throws(MediaError) {
        let isFirst = b.flag(), drops = 16...23 ~= type && b.flag(), number = b.number()
        guard number < 64, let l = looks[number], let f = films[l.film] else { throw .damaged }
        if l.needsMore, f.hasMore { throw .unsupported }
        func log(_ n: Int) -> Int { n < 2 ? 0 : Int.bitWidth - (n - 1).leadingZeroBitCount }
        if !isFirst {
            let isContinued = l.canContinue && b.flag(), start = b.take(log(f.wide * f.high))
            guard start < f.wide * f.high, start > 0 else { throw .damaged }
            if isContinued { guard let last else { throw .damaged }; self = last; self.isContinued = true } else { first = start }
            self.start = start
        }
        self.isFirst = isFirst; dropsKept = drops; look = number
        if !isContinued {
            b.skip(l.spare)
            switch b.number() { case 0: kind = .two; case 1: kind = .one; case 2: kind = .whole; default: throw .damaged }
            if l.hasShown { isShown = b.flag() }
            if type != 19, type != 20 {
                orderLow = b.take(f.orderBits)
                if !b.flag() { near = try HEVCNear(&b, f.near.count, f.near, isLast: true) } else {
                    let i = b.take(log(f.near.count))
                    guard i < f.near.count else { throw .damaged }
                    near = f.near[i]
                }
                if f.hasFar {
                    let n = f.far.isEmpty ? 0 : b.number(), m = b.number()
                    guard n + m <= 32 else { throw .damaged }
                    var turns = 0
                    for i in 0..<n + m {
                        var low = 0, isUsed = false
                        if i < n { let k = b.take(log(f.far.count)); guard k < f.far.count else { throw .damaged }; (low, isUsed) = f.far[k] } else { low = b.take(f.orderBits); isUsed = b.flag() }
                        if i == n { turns = 0 }
                        let isWhole = b.flag()
                        if isWhole { turns += b.number() }
                        // How far back it is, once this picture's own place is known.
                        far.append((isWhole ? low - turns << f.orderBits - orderLow : low, isUsed, isWhole))
                    }
                }
                if f.hasMotion { hasMotion = b.flag() }
            }
            if f.hasSoft { hasSoftBright = b.flag(); if f.colorKind > 0 { hasSoftColor = b.flag() } }
            if kind != .whole {
                let lists = kind == .two ? 2 : 1
                counts = l.counts
                if b.flag() { counts[0] = b.number() + 1; if lists == 2 { counts[1] = b.number() + 1 } }
                if lists == 1 { counts[1] = 0 }
                guard counts[0] < 17, counts[1] < 17 else { throw .damaged }
                let all = near.before.count { $0.isUsed } + near.after.count { $0.isUsed } + far.count { $0.isUsed }
                if l.canChangeLists, all > 1 { for i in 0..<lists where b.flag() { for _ in 0..<counts[i] { changes[i].append(min(b.take(log(all)), all - 1)) } } }
                if lists == 2 { hasNoSecondChange = b.flag() }
                if l.hasStart { isOtherStart = b.flag() }
                if hasMotion {
                    if lists == 2 { isMotionFromFirst = b.flag() }
                    if counts[isMotionFromFirst ? 0 : 1] > 1 { motionPlace = b.number(); guard motionPlace < counts[isMotionFromFirst ? 0 : 1] else { throw .damaged } }
                }
                if l.isWeighted && lists == 1 || l.isBothWeighted && lists == 2 { try readWeights(&b, f, lists) }
                merges = 5 - b.number()
                guard 1...5 ~= merges else { throw .damaged }
            }
            scale = l.scale + b.signedNumber()
            if l.hasColorOffsets { colorOffsets = SIMD2(b.signedNumber(), b.signedNumber()) }
            isSharp = l.isSharp; beta = l.beta; limit = l.limit
            if l.canChangeSmoothing, b.flag() { isSharp = b.flag(); if !isSharp { beta = b.signedNumber() * 2; limit = b.signedNumber() * 2 } }
            joins = l.joinsParts
            if l.joinsParts, hasSoftBright || hasSoftColor || !isSharp { joins = b.flag() }
        }
        if l.hasTiles || l.isRowByRow {
            // Where each row or tile begins shows by itself while reading.
            let n = b.number()
            if n > 0 { let size = b.number() + 1; guard size < 33, n < 20000 else { throw .damaged }; b.skip(n * size) }
        }
        if l.hasMore { let n = b.number(); guard n < 257 else { throw .damaged }; b.skip(8 * n) }
        b.skip(1); b.align()
        guard !b.isShort, -6 * (f.bits - 8)..<52 ~= scale else { throw .damaged }
    }
    private mutating func readWeights(_ b: inout FilmBits, _ f: HEVCFilm, _ lists: Int) throws(MediaError) {
        brightShift = b.number(); colorShift = f.colorKind > 0 ? brightShift + b.signedNumber() : 0
        guard brightShift < 8, 0..<8 ~= colorShift else { throw .damaged }
        for l in 0..<lists {
            let n = counts[l], bright = (0..<n).map { _ in b.flag() }, color = (0..<n).map { _ in f.colorKind > 0 && b.flag() }
            for i in 0..<n {
                var w = Weights()
                w.all[0].factor = 1 << Int32(brightShift); w.all[1].factor = 1 << Int32(colorShift); w.all[2].factor = w.all[1].factor
                if bright[i] { w.all[0].factor += Int32(b.signedNumber()); w.all[0].offset = Int32(b.signedNumber()) << Int32(f.bits - 8) }
                if color[i] {
                    for c in 1..<3 {
                        let v = w.all[c].factor + Int32(b.signedNumber())
                        w.all[c] = Weight(factor: v, offset: min(max(128 + Int32(b.signedNumber()) - (128 * v) >> Int32(colorShift), -128), 127) << Int32(f.colorBits - 8))
                    }
                }
                weights[l].append(w)
            }
        }
    }
}
