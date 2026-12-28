// Film/H264Blocks.swift
// Reads one part of a picture block by block, each of 16 by 16 pixels, and makes the pixels.

import MediaBits

/// A picture that others are made from, as a part of a picture sees it.
struct Reference {
    let frame: Frame, isLong: Bool
    /// The picture that has it, once that is there, and which half of it this is, if it is one.
    var whole: Frame? = nil, half: Int? = nil
}

/// One part of a picture, and all that is needed to read it.
struct H264Slice: Sendable { let unit: Unit, position: Int, part: H264Part, look: H264Look, lists: [[Reference]] }
/// All that is needed to make a picture, or one half of it. `orders` says when it is shown, and then when each half is.
struct H264Pass: Sendable { let half: Int?, orders: SIMD3<Int>, isReference: Bool, part: H264Part, parts: [H264Slice] }
/// A picture that is made in one go, or in two, one for each half.
struct H264Job: Sendable { let film: H264Film, frame: Frame, passes: [H264Pass] }

/// Makes one picture after the other.
struct H264Maker: ~Copyable {
    // Nobody has both in one film. They are large, so what isn't needed isn't there.
    private var plain: Home<H264Pictures<UInt8>>?, fine: Home<H264Pictures<UInt16>>?, isFine = false
    mutating func begin(_ j: H264Job) {
        isFine = j.film.bits.max() > 8
        if isFine { if fine == nil { fine = Home(H264Pictures()) }; fine!.value.begin(j) } else { if plain == nil { plain = Home(H264Pictures()) }; plain!.value.begin(j) }
    }
    mutating func goOn() -> Progress { isFine ? fine!.value.goOn() : plain!.value.goOn() }
}
/// The same for one kind of numbers.
struct H264Pictures<N: H264Number>: ~Copyable {
    /// Halves are made like pictures of half the height.
    private var blocks: H264Blocks<N>?, halves: H264Blocks<N>?, job: H264Job?, pass = 0, next = 0
    mutating func begin(_ j: H264Job) { job = j; pass = 0; begin() }
    private mutating func begin() {
        guard let j = job else { return }
        let p = j.passes[pass]
        next = 0
        if let h = p.half { Self.begin(&halves, j.film.half, j.frame.halves[h], p) } else { Self.begin(&blocks, j.film, j.frame, p) }
    }
    private static func begin(_ b: inout H264Blocks<N>?, _ f: H264Film, _ frame: Frame, _ p: H264Pass) {
        if b == nil || b!.film != f { b = H264Blocks(f) }
        b!.film = f
        b!.begin(frame, isReference: p.isReference, half: p.half)
    }
    mutating func goOn() -> Progress {
        guard let j = job else { return .done }
        let p = j.passes[pass], isHalf = p.half != nil, progress = isHalf ? Self.goOn(&halves!, p, &next) : Self.goOn(&blocks!, p, &next)
        if isHalf { j.frame.weave(N.self) }
        guard case .done = progress else { return progress }
        pass += 1
        if pass < j.passes.count { begin() } else { job = nil }
        return .more
    }
    private static func goOn(_ b: inout H264Blocks<N>, _ p: H264Pass, _ next: inout Int) -> Progress {
        while true {
            // What is damaged is left as it is, and the next part tried.
            switch b.goOn() { case .done: break; case let r: return r }
            if next == p.parts.count { break }
            b.begin(p.parts[next], orders: p.orders)
            next += 1
        }
        b.finish()
        return .done
    }
}

/// What a block is made of.
enum BlockKind: UInt8 {
    case none, small, middle, whole, plain, moved, skipped
    /// Whether it is guessed from around it.
    @inline(__always) var isIntra: Bool { rawValue &- 1 < 4 }
}

/// Where one of a block's small blocks is among those around it, eight in a row from the corner on.
@inline(__always) func cell(_ x: Int, _ y: Int) -> Int { (y &+ 1) &* 8 &+ x &+ 1 }

/// Decodes the blocks of a picture. What later blocks need of earlier ones is kept for the whole picture. `H264Writer` uses the same, so that
/// what it expects is what is seen.
struct H264Blocks<N: H264Number>: ~Copyable {
    typealias V = SIMD2<Int16>
    typealias Rows = N.Rows
    var film: H264Film
    let layout: PictureLayout, wide: Int, high: Int
    var planes: InlineArray<3, [N]>, motion: Motion
    /// Whether there are colours, and whether they are coded as brightness is, since there are as many. How many small blocks a block has of them.
    let hasColor: Bool, isAlike: Bool, across: Int, down: Int
    /// How many bits brightness has, or a colour. Nobody has to ask that where there are never more than eight.
    @inline(__always) func bits(_ c: Int) -> Int { N.bitWidth == 8 ? 8 : c == 0 ? film.bits.x : film.bits.y }

    // For each block: which part of the picture it is in, what it is, how coarse its numbers are, which quarters have numbers, which
    // blocks of 4 by 4 have some, and flags: 1, 2 and 4 for means that have numbers, 8 for frequencies of 8 by 8, 16 if it is one piece, 32 if
    // its motion was found.
    var parts: [Int32], kinds: [BlockKind], scales: [UInt8], quarters: [UInt8], numbered: [UInt16], flags: [UInt8]
    /// Which quarters found their motion on their own, and how colours are guessed.
    var directs: [UInt8], colorKinds: [UInt8]
    // For each four by four pixels: how many numbers, in which direction, and how motion differs from what was guessed.
    var counts: [UInt8], colorCounts: [UInt8], directions: [Int8], changes: [SIMD4<UInt8>]
    /// Each part of the picture, for what is smoothed later.
    var smoothing: [(kind: Int, alpha: Int, beta: Int, colors: SIMD2<Int>)] = []

    // The picture that is made: how many blocks of each row are done, how many rows are, and are smooth, and how many bands are out.
    var frame: Frame?, isReference = false, rowCounts: [Int32], rowsDone = 0, rowsSmooth = 0, bandsOut = 0

    // The part that is read.
    var isPartDone = true, isRead = false, isFresh = false, skips = -1, isMoving = false, toMake: (parts: Int, whole: Int, hasEights: Bool)?
    /// How many bands of each picture in the lists are known to be there.
    var known = InlineArray<384, Int32>(repeating: 0)
    /// The numbers of those bands that were used already, for each picture in the lists.
    var pixels: [[N]] = []
    var part: H264Part?, look: H264Look?, partNumber: Int32 = -1, orders = SIMD3<Int>.zero
    var bits = FilmBits([]), reader: Arithmetic<2048>
    var lists: [[Reference]] = [[], []]
    var weights: [[Weights]] = [[], []], weightShifts = SIMD2(0, 0), isWeighed = false, isBetween = false, isArithmetic = false
    /// Which pictures the lists have, 64 for each.
    var numbersOfPictures = InlineArray<384, Int32>(repeating: -1)
    var isTwo = false, scale = 0, lastChange = 0
    /// What frequencies are multiplied with, for 6 lists and 52 steps, or more for numbers with more bits. These count from the finest one on.
    var factors4: [Int32] = [], factors8: [Int32] = [], matrices: H264Matrices?, steps = 52
    /// Whether the block that is read has no frequencies, but what is missing to be exactly as it was.
    var isExact = false
    /// For pictures between two others: how far between them, for each pair, and which one of the first list a number stands for.
    var between: [Int32] = [], betweenAt = SIMD3(0, 0, 0)

    // Films can take a picture as two halves, each with every other line. A half is made like a picture. In whole pictures, each pair of blocks
    // above each other can have the upper and lower half of its pixels, or every other line each.
    /// Which half this picture is, if it is one, whether there are pairs, and which blocks have every other line.
    var half: Int?, isPaired = false, cuts: [UInt8]
    /// Whether the block that is read has every other line, and if so, from which on.
    var isCut = false, own = 0
    /// Which lists it uses: from 0 on whole pictures, from 128 on halves as the upper half sees them, from 256 on as the lower one does.
    var set = 0
    /// The motion of a band of another picture, and which one that is.
    var motionThere = Motion(), motionOf = SIMD2<Int32>(-1, -1)
    /// How those pictures lie, and the block in them. How its own pixels lie, from the first on.
    let halfLayout: PictureLayout
    var source: PictureLayout, line = 0, brightAt = 0, colorAt = 0, step = 0, colorStep = 0, halvesOut = 0
    /// In a pair, what is at the left of each four pixels: which row of blocks, and which small one in that. And whether the lower block of a pair
    /// is known to be skipped, or its kind.
    var leftRows = InlineArray<4, Int>(repeating: 0), leftSmall = InlineArray<4, Int>(repeating: 0), cornerSmall = 3, isNextSkipped: Bool?

    // The block that is read.
    var x = 0, y = 0, at = 0, hasLeft = false, hasTop = false, hasCorner = false, hasRight = false, leftAt = 0, topAt = 0, cornerAt = 0, rightAt = 0
    // Its four by four pixels and those around it, eight in a row, from the corner on.
    var v = InlineArray<128, V>(repeating: .zero), places = InlineArray<128, Int8>(repeating: -2), isFar = InlineArray<128, UInt8>(repeating: 0)
    var change = InlineArray<64, SIMD4<UInt8>>(repeating: .zero), count = InlineArray<256, UInt8>(repeating: 0), direction = InlineArray<64, Int8>(repeating: -1)
    // What it has for brightness, and after 256 numbers or 16 means, for each colour. `count` has 64 for each of them.
    var numbers = N.Waves(repeating: 0), means = InlineArray<64, Int32>(repeating: 0)
    var isMean = InlineArray<64, UInt8>(repeating: 0), numberedColors = SIMD2<UInt16>.zero
    var found = InlineArray<64, UInt8>(repeating: 0), values = InlineArray<64, Int32>(repeating: 0)
    var rows = Rows(repeating: .zero), rows2 = Rows(repeating: .zero)
    /// The way through a block, which isn't the same for every other line.
    var zigzag4: InlineArray<16, UInt8>, zigzag8: InlineArray<64, UInt8>, place8: InlineArray<64, UInt8>, last8: InlineArray<64, UInt8>, isZigzagCut = false

    init(_ f: H264Film) {
        film = f; wide = f.wide; high = f.high
        layout = f.layout; halfLayout = f.halfLayout; source = layout; cuts = [UInt8](repeating: 0, count: f.isAdaptive ? f.wide * f.high : 0)
        let n = f.wide * f.high
        hasColor = f.colorKind > 0; isAlike = f.colorKind == 3; across = 4 >> f.fewer.x; down = 4 >> f.fewer.y
        planes = [[N](repeating: 0, count: layout.size), [N](repeating: 1 << N(f.bits.y - 1), count: layout.size(plane: 1)), [N](repeating: 1 << N(f.bits.y - 1), count: layout.size(plane: 2))]
        motion = Motion(blocks: n * 16)
        parts = [Int32](repeating: -1, count: n); kinds = [BlockKind](repeating: .none, count: n); scales = [UInt8](repeating: 0, count: n)
        quarters = scales; flags = scales; directs = scales; colorKinds = scales; numbered = [UInt16](repeating: 0, count: n)
        counts = [UInt8](repeating: 0, count: n * 16); colorCounts = [UInt8](repeating: 0, count: n * 2 * across * down); directions = [Int8](repeating: 2, count: n * 16)
        changes = [SIMD4<UInt8>](repeating: .zero, count: n * 16)
        rowCounts = [Int32](repeating: 0, count: f.high)
        reader = Arithmetic([])
        zigzag4 = InlineArray { H264Matrices.zigzag4[$0] }
        zigzag8 = InlineArray { H264Matrices.zigzag8[$0] }; place8 = InlineArray { H264Tables.place8[$0] }; last8 = InlineArray { H264Tables.last8[$0] }
    }

    /// Takes the way through blocks that have every other line, or all.
    mutating func setZigzag(_ isCut: Bool) {
        isZigzagCut = isCut
        zigzag4 = InlineArray { (isCut ? H264Matrices.cut4 : H264Matrices.zigzag4)[$0] }; zigzag8 = InlineArray { (isCut ? H264Matrices.cut8 : H264Matrices.zigzag8)[$0] }
        place8 = InlineArray { (isCut ? H264Tables.placeCut8 : H264Tables.place8)[$0] }
    }

    // MARK: - A picture

    /// Begins a picture, or a half of one.
    mutating func begin(_ f: Frame, isReference: Bool, half: Int? = nil) {
        frame = f; self.isReference = isReference; self.half = half; motionOf = SIMD2(-1, -1); motionThere = Motion()
        isPaired = film.isAdaptive && half == nil; isCut = half != nil; own = half ?? 0; set = 0; source = layout; halvesOut = 0
        if isCut != isZigzagCut { setZigzag(isCut) }
        @inline(__always) func fill<T: BitwiseCopyable>(_ a: inout [T], _ v: T) { var m = a.mutableSpan; for i in m.indices { m[i] = v } }
        fill(&parts, -1); fill(&kinds, .none); fill(&rowCounts, 0)
        fill(&motion.places, -1); fill(&motion.pictures, -1); fill(&motion.vectors, .zero)
        rowsDone = 0; rowsSmooth = 0; bandsOut = 0; isPartDone = true
        smoothing.removeAll(keepingCapacity: true)
        partNumber = -1
    }
    /// A block is complete. Returns whether another band is.
    mutating func settle() -> Bool {
        if isFresh { rowCounts[y] += 1 }
        guard x == wide - 1 else { return false }
        while rowsDone < high, rowCounts[rowsDone] == wide { rowsDone += 1 }
        if isPaired { while rowsSmooth + 2 < rowsDone & ~1 { smooth(pairs: rowsSmooth); rowsSmooth += 2 }; return show(rowsSmooth * 16 - 8) }
        // Pixels are guessed from those of the row above as they were before those were smoothed.
        while rowsSmooth < rowsDone - 1 { smooth(rowsSmooth); rowsSmooth += 1 }
        // The last three rows of pixels still change with the next blocks.
        return show(rowsSmooth * 16 - 3)
    }
    /// For who writes a film: all blocks up to those of a row are there. Smooths and shows what can be.
    mutating func settle(row y: Int) -> Bool {
        rowsDone = y + 1
        while rowsSmooth < rowsDone - 1 { smooth(rowsSmooth); rowsSmooth += 1 }
        return show(rowsSmooth * 16 - 3)
    }
    /// Smooths and shows what is left. What is missing is black.
    mutating func finish() {
        if rowsDone < high {
            for at in 0..<wide * high where parts[at] < 0 {
                for c in 0..<3 {
                    let l = layout.fewer(c), s = layout.stride >> l.x, first = layout.start(c, y: at / wide * 16 >> l.y) + at % wide * 16 >> l.x, v: N = c == 0 ? 0 : 1 << N(bits(1) - 1)
                    for j in 0..<16 >> l.y { for i in 0..<16 >> l.x { planes[c][first + j * s + i] = v } }
                }
            }
        }
        while rowsSmooth < high { if isPaired { smooth(pairs: rowsSmooth); rowsSmooth += 2 } else { smooth(rowsSmooth); rowsSmooth += 1 } }
        _ = show(layout.height)
        frame = nil
    }
    /// Leaves a picture that nobody else needs.
    mutating func leave() { for _ in 0..<layout.count { frame!.add(N.band([], Motion())) }; frame = nil }
    /// Gives away the bands that are complete with the first rows of pixels.
    mutating func show(_ rows: Int) -> Bool {
        let before = bandsOut
        while bandsOut < layout.count, rows >= min((bandsOut + 1) * layout.high, layout.height) {
            let k = bandsOut
            var all: [N] = [], m = Motion()
            all.reserveCapacity(layout.size(k))
            for c in 0..<3 { layout.add(k, &planes[c], isColor: c > 0, to: &all) }
            if isReference {
                let r = k * layout.high / 16..<min((k + 1) * layout.high / 16, high)
                m = motion.rows(r, wide: wide, high: high)
                if isPaired { m.cuts = Array(cuts[r.lowerBound * wide..<r.upperBound * wide]) }
            }
            frame!.add(N.band(all, m))
            bandsOut += 1
        }
        if isReference, let f = frame, !f.halves.isEmpty { showHalves(f, bandsOut == layout.count ? layout.height : bandsOut * layout.high) }
        return bandsOut > before
    }

    // MARK: - A part of a picture

    /// Begins a part.
    mutating func begin(_ s: H264Slice, orders: SIMD3<Int>) {
        let p = s.part, l = s.look
        part = p; look = l; lists = s.lists; self.orders = orders
        if isPaired {
            // Every other line comes from halves: from the one of each picture that is like the own one, then from the other.
            for h in 0..<2 { for l in 0..<2 { lists.append(s.lists[l].flatMap { r in [h, 1 - h].map { Reference(frame: r.frame.halves[$0], isLong: r.isLong, whole: r.frame, half: $0) } }) } }
        }
        for l in 0..<lists.count { for (i, r) in lists[l].enumerated().prefix(64) { numbersOfPictures[l * 64 + i] = r.frame.number } }
        for i in 0..<lists.count * 64 { known[i] = 0 }
        pixels.removeAll(keepingCapacity: true)
        for _ in 0..<(lists.count * 64 - 64 + lists[lists.count - 1].count) * layout.count { pixels.append([]) }
        partNumber += 1
        smoothing.append((p.smoothing, p.alpha, p.beta, l.colorOffsets))
        isTwo = p.kind == .two; isArithmetic = l.isArithmetic
        weights = p.weights; weightShifts = SIMD2(p.brightShift, p.colorShift); isWeighed = !weights[0].isEmpty; isBetween = isTwo && l.bothWeighted == 2
        scale = p.scale + 6 * (bits(0) - 8); lastChange = 0
        setFactors(l.matrices ?? H264Matrices.flat)
        if isTwo { setBetween() }
        at = p.first
        isRead = false; skips = -1
        guard at < wide * high else { return }
        isPartDone = false
        x = at % wide; y = at / wide
        if isPaired { y *= 2; at = y * wide + x; guard y < high else { isPartDone = true; return } }
        if l.isArithmetic {
            reader = Arithmetic(s.unit.data)
            reader.start(at: (s.position + 7) / 8)
            let c = p.kind == .whole ? 0 : p.start
            for i in 0..<460 {
                let m = Int(H264Tables.contexts[i * 8 + c * 2]), n = Int(H264Tables.contexts[i * 8 + c * 2 + 1])
                let s = min(max((m * min(max(p.scale, 0), 51)) >> 4 + n, 1), 126)
                reader.states[i] = UInt8(s < 64 ? (63 - s) << 1 : (s - 64) << 1 | 1)
            }
            if isAlike {
                // Each colour learns on its own, from the same beginning.
                for p in 1..<3 { for i in 85..<460 { reader.states[p * 375 + i] = reader.states[i] } }
                for p in 0..<3 {
                    for i in 0..<4 {
                        let (m, n) = H264Tables.contextsOfEights[c * 4 + i], s = min(max((m * min(max(part!.scale, 0), 51)) >> 4 + n, 1), 126)
                        reader.states[1210 + p * 4 + i] = UInt8(s < 64 ? (63 - s) << 1 : (s - 64) << 1 | 1)
                    }
                }
            }
        } else { bits = FilmBits(s.unit.data, at: s.position) }
    }
    /// Goes on until the part ends, another band is done, or something of another picture is missing.
    mutating func goOn() -> Progress {
        while !isPartDone {
            if !isRead {
                // How things had moved in another picture has to be known.
                if isTwo, let (f, k) = missingMotion() { return .waits(f, k) }
                isFresh = parts[at] < 0
                guard read() else {
                    if isFresh { parts[at] = -1 }
                    // Nothing of it may get into another block.
                    for i in 0..<1024 { numbers[i] = 0 }
                    for i in 0..<64 { means[i] = 0 }
                    for i in 0..<64 { isMean[i] = 0 }
                    isPartDone = true
                    break
                }
                isRead = true
            }
            if isMoving { if let (f, k) = missing() { return .waits(f, k) }; move(); isMoving = false }
            if let m = toMake { make(m.parts, m.whole, m.hasEights); toMake = nil }
            isRead = false
            let isMore = settle()
            isPartDone = isLast() || !advance()
            if isMore { return .more }
        }
        return .done
    }
    /// Reads a block, which is drawn later. Returns false if it is damaged.
    mutating func read() -> Bool {
        isMoving = false; toMake = nil
        if isPaired { return readPaired() }
        if isArithmetic {
            begin()
            if part!.kind == .whole || !isSkipped() { return block(part!) }
            skip(); lastChange = 0
            return true
        }
        if part!.kind != .whole {
            if skips < 0 { skips = bits.number(); if skips > wide * high - at || !bits.hasMore && skips == 0 { return false } }
            if skips > 0 { begin(); skip(); skips -= 1; return true }
            skips = -1
        }
        begin()
        return block(part!) && !bits.isShort
    }
    /// Whether nothing follows the block that was read.
    mutating func isLast() -> Bool { isPaired && y & 1 == 0 ? false : isArithmetic ? reader.isEnd() || reader.isShort : skips <= 0 && !bits.hasMore }
    /// The first band whose motion is needed and that isn't there yet.
    mutating func missingMotion() -> (Frame, Int)? {
        guard let r = lists[1].first else { return nil }
        func missing(_ f: Frame, _ row: Int) -> (Frame, Int)? { let k = f.layout.band(row); return k >= f.count ? (f, k) : nil }
        if film.isMixed {
            if half != nil { return r.frame.isHalf ? missing(r.frame, y * 16) : missing(r.whole!, y * 32) }
            if r.frame.isHalf { return missing(r.frame.halves[0], y / 2 * 16) ?? missing(r.frame.halves[1], y / 2 * 16) }
            return missing(r.frame, y * 16)
        }
        let k = r.frame.layout.band(y * 16)
        if k < known[64] { return nil }
        known[64] = Int32(r.frame.count)
        return k >= known[64] ? (r.frame, k) : nil
    }
    /// The first band of another picture that the block needs and that isn't there yet.
    mutating func missing() -> (Frame, Int)? {
        let isOne = flags[at] & 16 != 0
        for l in 0..<(isTwo ? 2 : 1) {
            for i in stride(from: 0, to: isOne ? 1 : 16, by: 1) {
                let c = (l &<< 6 &+ cell(i & 3, i &>> 2)) & 127, p = Int(places[c])
                guard p >= 0, p < lists[set &>> 6 &+ l].count else { continue }
                let k = source.band(line &+ (isOne ? 16 : i &>> 2 &* 4 &+ 4) &+ Int(v[c].y) &>> 2 &+ 3), n = set &+ (l &<< 6 &+ p) & 127
                if k < known[n] { continue }
                let f = lists[set &>> 6 &+ l][p].frame
                known[n] = Int32(f.count)
                if k >= known[n] { return (f, k) }
            }
        }
        return nil
    }
    mutating func advance() -> Bool {
        if isPaired { if y & 1 == 0 { y += 1 } else { y -= 1; x += 1; if x == wide { x = 0; y += 2 } }; at = y * wide + x; return y < high }
        at += 1; x += 1; if x == wide { x = 0; y += 1 }
        return y < high
    }

    mutating func setFactors(_ m: H264Matrices) {
        // Most parts of a film have the same.
        if m == matrices { return }
        matrices = m; steps = 52 + 6 * (max(film.bits.x, film.bits.y) - 8)
        let four: [[Int]] = [[10, 16, 13], [11, 18, 14], [13, 20, 16], [14, 23, 18], [16, 25, 20], [18, 29, 23]]
        let eight: [[Int]] = [[20, 18, 32, 19, 25, 24], [22, 19, 35, 21, 28, 26], [26, 23, 42, 24, 33, 31], [28, 25, 45, 26, 35, 33], [32, 28, 51, 30, 40, 38], [36, 32, 58, 34, 46, 43]]
        factors4 = []; factors8 = []
        for l in 0..<6 { for q in 0..<steps { for i in 0..<16 {
            let a = i & 1, b = i >> 2 & 1
            factors4.append(Int32(Int(m.four[l][i]) * four[q % 6][a & b == 1 ? 1 : a | b == 0 ? 0 : 2] << (q / 6)))
        } } }
        for l in 0..<(isAlike ? 6 : 2) { for q in 0..<steps { for i in 0..<64 {
            let a = i & 7, b = i >> 3, k = a % 4 == 0 && b % 4 == 0 ? 0 : a % 2 == 1 && b % 2 == 1 ? 1 : a % 4 == 2 && b % 4 == 2 ? 2 : a % 4 == 0 && b % 2 == 1 || a % 2 == 1 && b % 4 == 0 ? 3 : a % 4 == 0 && b % 4 == 2 || a % 4 == 2 && b % 4 == 0 ? 4 : 5
            factors8.append(Int32(Int(m.eight[l][i]) * eight[q % 6][k] << (q / 6)))
        } } }
    }
    /// How far this picture is between each pair of others, in parts of 256.
    mutating func setBetween() {
        between = []
        for s in 0..<lists.count / 2 {
            betweenAt[s] = between.count
            for a in lists[s * 2] {
                for b in lists[s * 2 + 1] {
                    let d = min(max(b.frame.order - a.frame.order, -128), 127), e = min(max(orders[s] - a.frame.order, -128), 127)
                    between.append(a.isLong || b.isLong || d == 0 ? 0x7FFF : Int32(min(max((e * ((16384 + abs(d / 2)) / d) + 32) >> 6, -1024), 1023)))
                }
            }
        }
    }

    // MARK: - A block

    /// Looks at what is around the next block.
    mutating func begin() {
        parts[at] = partNumber
        if isPaired { return beginPaired() }
        leftAt = at - 1; topAt = at - wide; cornerAt = topAt - 1; rightAt = topAt + 1
        line = y * 16; step = layout.stride; colorStep = layout.colorStride
        brightAt = layout.start + line * step + x * 16; colorAt = layout.start(1, y: line >> layout.fewer.y) + x * 16 >> layout.fewer.x
        hasLeft = x > 0 && parts[leftAt] == partNumber
        hasTop = y > 0 && parts[topAt] == partNumber
        hasCorner = x > 0 && y > 0 && parts[topAt - 1] == partNumber
        hasRight = y > 0 && x + 1 < wide && parts[topAt + 1] == partNumber
        clear()
    }
    /// Looks at how many numbers the small blocks around it have. Blocks without any needn't know, and most have none.
    mutating func beginCounts() {
        for i in 0..<256 { count[i] = 0 }
        // Those of blocks that aren't there are 64.
        if isPaired { return beginPairedCounts() }
        let row = wide * 4, first = y * 4 * row + x * 4
        for i in 0..<4 {
            count[cell(i, -1) & 63] = hasTop ? counts[first - row + i] : 64
            count[cell(-1, i) & 63] = hasLeft ? counts[first + i * row - 1] : 64
        }
        for c in 0..<2 {
            for i in 0..<across { count[(64 + c * 64 + cell(i, -1)) & 255] = hasTop ? colorCounts[colorSmall(c, x, y - 1, i, down - 1)] : 64 }
            for i in 0..<down { count[(64 + c * 64 + cell(-1, i)) & 255] = hasLeft ? colorCounts[colorSmall(c, x - 1, y, across - 1, i)] : 64 }
        }
    }
    /// The number of a small block of a colour in a block.
    @inline(__always) mutating func colorSmall(_ c: Int, _ x: Int, _ y: Int, _ i: Int, _ j: Int) -> Int { ((c &* high &+ y) &* down &+ j) &* wide &* across &+ x &* across &+ i }
    /// Nothing is known of the block yet.
    @inline(__always) mutating func clear() { numbered[at] = 0; flags[at] = 0; quarters[at] = 0; directs[at] = 0; colorKinds[at] = 0 }
    /// - Parameter isEmpty: Whether it has no numbers at all.
    @inline(__always) mutating func keepCounts(isEmpty: Bool = false) {
        let row = wide &* 4, first = y &* 4 &* row &+ x &* 4
        do { var m = counts.mutableSpan; for j in 0..<4 { for i in 0..<4 { m[first &+ j &* row &+ i] = isEmpty ? 0 : count[cell(i, j) & 63] } } }
        let n = across, rows = down, line = wide &* n
        var m = colorCounts.mutableSpan
        for c in 0..<2 {
            let first = (c &* high &+ y) &* rows &* line &+ x &* n
            for j in 0..<rows { for i in 0..<n { m[first &+ j &* line &+ i] = isEmpty ? 0 : count[(64 &+ c &* 64 &+ cell(i, j)) & 255] } }
        }
    }
    /// Looks at how what is around it has moved.
    mutating func beginMotion() {
        if isPaired { return beginPairedMotion() }
        let row = wide &* 4, first = y &* 4 &* row &+ x &* 4, half = wide &* 2, corner = y &* 2 &* half &+ x &* 2
        do {
            let vectors = motion.vectors.span, all = motion.places.span
            for l in 0..<(isTwo ? 2 : 1) {
                let k = l &<< 6, vs = l &* wide &* high &* 16 &+ first, ps = l &* wide &* high &* 4 &+ corner
                for i in 0..<16 { places[(k &+ cell(i & 3, i &>> 2)) & 127] = -2 }
                for i in 0..<4 {
                    let a = (k &+ cell(i, -1)) & 127, b = (k &+ cell(-1, i)) & 127
                    places[a] = hasTop ? all[ps &- half &+ i &>> 1] : -2; v[a] = hasTop ? vectors[vs &- row &+ i] : .zero
                    places[b] = hasLeft ? all[ps &+ (i &>> 1) &* half &- 1] : -2; v[b] = hasLeft ? vectors[vs &+ i &* row &- 1] : .zero
                }
                let c = (k &+ cell(4, -1)) & 127, d = (k &+ cell(-1, -1)) & 127
                places[c] = hasRight ? all[ps &- half &+ 2] : -2; v[c] = hasRight ? vectors[vs &- row &+ 4] : .zero
                places[d] = hasCorner ? all[ps &- half &- 1] : -2; v[d] = hasCorner ? vectors[vs &- row &- 1] : .zero
            }
        }
        guard isArithmetic else { return }
        let above = hasTop ? Int(directs[topAt]) : 0, left = hasLeft ? Int(directs[leftAt]) : 0
        for l in 0..<(isTwo ? 2 : 1) {
            for i in 0..<4 {
                let a = (l &<< 6 &+ cell(i, -1)) & 127, b = (l &<< 6 &+ cell(-1, i)) & 127
                isFar[a] = places[a] > 0 && above &>> (2 &+ i &>> 1) & 1 == 0 ? 1 : 0
                isFar[b] = places[b] > 0 && left &>> (1 &+ i & 2) & 1 == 0 ? 1 : 0
            }
        }
        let changes = changes.span
        for i in 0..<4 {
            change[cell(i, -1) & 63] = hasTop ? changes[first &- row &+ i] : .zero
            change[cell(-1, i) & 63] = hasLeft ? changes[first &+ i &* row &- 1] : .zero
        }
    }
    mutating func keepMotion() {
        let row = wide &* 4, first = y &* 4 &* row &+ x &* 4, half = wide &* 2, corner = y &* 2 &* half &+ x &* 2
        for l in 0..<(isTwo ? 2 : 1) {
            let k = l &<< 6, vs = l &* wide &* high &* 16 &+ first, ps = l &* wide &* high &* 4 &+ corner
            do {
                var m = motion.vectors.mutableSpan
                var d = m.mutableBytes
                for i in 0..<4 {
                    let a = k &+ cell(0, i), r = SIMD8(lowHalf: SIMD4(lowHalf: v[a & 127], highHalf: v[(a &+ 1) & 127]), highHalf: SIMD4(lowHalf: v[(a &+ 2) & 127], highHalf: v[(a &+ 3) & 127]))
                    d.storeBytes(of: r, toByteOffset: (vs &+ i &* row) &* 4, as: SIMD8<Int16>.self)
                }
            }
            for i in 0..<4 {
                let p = places[(k &+ cell((i & 1) &* 2, i & 2)) & 127], at = ps &+ (i &>> 1) &* half &+ i & 1
                motion.places[at] = p
                motion.pictures[at] = p >= 0 ? numbersOfPictures[set &+ (l &<< 6 | Int(p) & 63)] : -1
            }
        }
        if isArithmetic { var m = changes.mutableSpan; for i in 0..<16 { m[first &+ (i &>> 2) &* row &+ i & 3] = change[cell(i & 3, i &>> 2) & 63] } }
    }
    /// A block that isn't made from other pictures has no motion.
    mutating func keepNoMotion() {
        if part!.kind == .whole { return }
        let row = wide * 4, first = y * 4 * row + x * 4
        for j in 0..<4 { for i in 0..<4 { changes[first + j * row + i] = .zero } }
    }

    // MARK: - What there is to read

    mutating func isSkipped() -> Bool {
        let c = (hasLeft && kinds[leftAt] != .skipped ? 1 : 0) + (hasTop && kinds[topAt] != .skipped ? 1 : 0)
        return reader.bit((isTwo ? 24 : 11) + c) == 1
    }
    /// A block of which nothing is said is where it is expected to be.
    mutating func skip() {
        kinds[at] = .skipped; scales[at] = UInt8(scale)
        beginMotion()
        for i in 0..<64 { change[i] = .zero }
        if isTwo { directs[at] = 15; direct(15) } else {
            fill(0, 0, 0, 4, 4, usualMotion(), 0)
            flags[at] = 16
        }
        keepMotion(); keepCounts(isEmpty: true)
        isMoving = true
    }
    /// How a block has moved of which nothing is said.
    mutating func usualMotion() -> V {
        let a = cell(-1, 0), b = cell(0, -1)
        let isStill = !hasLeft || !hasTop || places[a & 127] == 0 && v[a & 127] == .zero || places[b & 127] == 0 && v[b & 127] == .zero
        return isStill ? .zero : guess(0, 0, 0, 0, 4, 0)
    }
    mutating func block(_ p: H264Part) -> Bool {
        var kind = 0
        if isArithmetic { kind = readKind(p.kind) } else { kind = bits.number(); if p.kind == .one { kind = kind < 5 ? kind : kind + 95 } else if p.kind == .two { kind = kind < 23 ? kind : kind + 77 } else { kind += 100 } }
        if kind == 125 { return plain() }
        if kind > 125 || p.kind == .one && kind == 4 && isArithmetic { return false }
        var parts = 0, isWhole = false, hasEights = false
        if kind >= 100 {
            let k = kind - 100
            if k == 0 {
                hasEights = look!.hasEights && readEights()
                kinds[at] = hasEights ? .middle : .small
                readDirections(hasEights)
            } else { kinds[at] = .whole; isWhole = true; parts = (k > 12 ? 15 : 0) | (hasColor && !isAlike ? (k - 1) / 4 % 3 : 0) << 4 }
            colorKinds[at] = hasColor && !isAlike ? UInt8(min(readColorKind(), 4)) : 0
            if colorKinds[at] > 3 { return false }
            keepNoMotion()
            if p.kind != .whole { forgetMotion() }
            if !isWhole { parts = readParts(isIntra: true) }
            if parts < 0 { return false }
            return rest(parts, isWhole ? (kind - 101) & 3 : -1, hasEights)
        }
        kinds[at] = .moved
        beginMotion()
        for j in 0..<4 { for i in 0..<4 { change[cell(i, j) & 63] = .zero } }
        var canHaveEights = true
        if isTwo && kind == 22 || !isTwo && kind >= 3 { if !quarterBlocks(kind == 4, &canHaveEights) { return false } }
        else if isTwo && kind == 0 { directs[at] = 15; direct(15); canHaveEights = film.isDirectCoarse }
        else if !largeBlocks(kind) { return false }
        keepMotion()
        parts = readParts(isIntra: false)
        if parts < 0 { return false }
        if parts & 15 != 0, look!.hasEights, canHaveEights { hasEights = readEights() }
        return rest(parts, -1, hasEights)
    }
    mutating func forgetMotion() {
        // Whoever comes later must see that there is none.
        let half = wide * 2, corner = y * 2 * half + x * 2
        for l in 0..<(isTwo ? 2 : 1) { let ps = l * wide * high * 4 + corner; for j in 0..<2 { for i in 0..<2 { motion.places[ps + j * half + i] = -1; motion.pictures[ps + j * half + i] = -1 } } }
        let row = wide * 4, first = y * 4 * row + x * 4
        for l in 0..<(isTwo ? 2 : 1) { for j in 0..<4 { for i in 0..<4 { motion.vectors[l * wide * high * 16 + first + j * row + i] = .zero } } }
    }

    mutating func readKind(_ k: PartKind) -> Int {
        @inline(__always) func whole(_ base: Int, _ isAlone: Bool) -> Int {
            // `isAlone`: in pictures that aren't made from others, each question is counted on its own.
            if reader.isEnd() { return 125 }
            var v = 101
            let s = isAlone ? 1 : 0
            v += 12 * reader.bit(base + 1)
            if reader.bit(base + 2) == 1 { v += 4 + 4 * reader.bit(base + 2 + s) }
            v += 2 * reader.bit(base + 3 + s)
            return v + reader.bit(base + 3 + 2 * s)
        }
        switch k {
        case .whole:
            let c = (hasLeft && kinds[leftAt] != .small && kinds[leftAt] != .middle ? 1 : 0) + (hasTop && kinds[topAt] != .small && kinds[topAt] != .middle ? 1 : 0)
            return reader.bit(3 + c) == 0 ? 100 : whole(5, true)
        case .one:
            if reader.bit(14) == 0 { return reader.bit(15) == 0 ? 3 * reader.bit(16) : 2 - reader.bit(17) }
            return reader.bit(17) == 0 ? 100 : whole(17, false)
        case .two:
            let c = (hasLeft && kinds[leftAt] != .skipped && flags[leftAt] & 32 == 0 ? 1 : 0) + (hasTop && kinds[topAt] != .skipped && flags[topAt] & 32 == 0 ? 1 : 0)
            if reader.bit(27 + c) == 0 { flags[at] |= 32; return 0 }
            if reader.bit(30) == 0 { return 1 + reader.bit(32) }
            var v = reader.bit(31) << 3
            v |= reader.bit(32) << 2; v |= reader.bit(32) << 1; v |= reader.bit(32)
            if v < 8 { return v + 3 }
            if v == 13 { return reader.bit(32) == 0 ? 100 : whole(32, false) }
            if v == 14 { return 11 }
            if v == 15 { return 22 }
            return (v << 1 | reader.bit(32)) - 4
        }
    }
    mutating func readEights() -> Bool {
        let is8 = isArithmetic ? reader.bit(399 + (hasLeft ? Int(flags[leftAt] >> 3 & 1) : 0) + (hasTop ? Int(flags[topAt] >> 3 & 1) : 0)) == 1 : bits.flag()
        if is8 { flags[at] |= 8 }
        return is8
    }
    /// Looks at the directions in which small blocks around this one are guessed.
    mutating func beginDirections() {
        let row = wide * 4, first = y * 4 * row + x * 4, isAlone = look!.isIntraAlone
        @inline(__always) func isThere(_ has: Bool, _ k: BlockKind) -> Bool { has && (k.isIntra || !isAlone) }
        let left = hasLeft && isThere(true, kinds[leftAt]), top = hasTop && isThere(true, kinds[topAt])
        if isPaired { return beginPairedDirections(left, top) }
        for i in 0..<4 {
            direction[cell(i, -1) & 63] = !top ? -1 : kinds[topAt] == .small || kinds[topAt] == .middle ? directions[first - row + i] : 2
            direction[cell(-1, i) & 63] = !left ? -1 : kinds[leftAt] == .small || kinds[leftAt] == .middle ? directions[first + i * row - 1] : 2
        }
    }
    /// The direction that is expected for a small block: one like those around it.
    @inline(__always) mutating func usualDirection(_ i: Int, _ j: Int) -> Int { let d = min(direction[cell(i - 1, j) & 63], direction[cell(i, j - 1) & 63]); return d < 0 ? 2 : Int(d) }
    mutating func keepDirections() {
        let row = wide * 4, first = y * 4 * row + x * 4
        for j in 0..<4 { for i in 0..<4 { directions[first + j * row + i] = direction[cell(i, j) & 63] } }
    }
    /// The direction in which each small block is guessed.
    mutating func readDirections(_ hasEights: Bool) {
        beginDirections()
        for k in stride(from: 0, to: 16, by: hasEights ? 4 : 1) {
            let i = k & 1 | k >> 1 & 2, j = k >> 1 & 1 | k >> 2 & 2, usual = usualDirection(i, j)
            var d = usual
            if isArithmetic {
                if reader.bit(68) == 0 { d = reader.bit(69); d |= reader.bit(69) << 1; d |= reader.bit(69) << 2; if d >= usual { d += 1 } }
            } else if !bits.flag() { d = bits.take(3); if d >= usual { d += 1 } }
            for q in 0..<(hasEights ? 2 : 1) { for p in 0..<(hasEights ? 2 : 1) { direction[cell(i + p, j + q) & 63] = Int8(d) } }
        }
        keepDirections()
    }
    mutating func readColorKind() -> Int {
        guard isArithmetic else { return bits.number() }
        let c = (hasLeft && colorKinds[leftAt] != 0 ? 1 : 0) + (hasTop && colorKinds[topAt] != 0 ? 1 : 0)
        return reader.bit(64 + c) == 0 ? 0 : reader.bit(67) == 0 ? 1 : reader.bit(67) == 0 ? 2 : 3
    }
    /// Which quarters have numbers, and above them, whether colours have.
    mutating func readParts(isIntra: Bool) -> Int {
        guard isArithmetic else {
            let k = bits.number()
            if !hasColor || isAlike {
                guard k < 16 else { return -1 }
                let intra: InlineArray<16, UInt8> = [15, 0, 7, 11, 13, 14, 3, 5, 10, 12, 1, 2, 4, 8, 6, 9], inter: InlineArray<16, UInt8> = [0, 1, 2, 4, 8, 3, 5, 10, 12, 15, 7, 11, 13, 14, 6, 9]
                return Int(isIntra ? intra[k] : inter[k])
            }
            return k < 48 ? Int(isIntra ? H264Tables.intraParts[k] : H264Tables.interParts[k]) : -1
        }
        let a = !hasLeft ? 15 : isPaired ? leftQuarters() : Int(quarters[leftAt]), b = hasTop ? Int(quarters[topAt]) : 15
        var c = 0
        c = reader.bit(73 + (a >> 1 & 1 ^ 1) + 2 * (b >> 2 & 1 ^ 1))
        c |= reader.bit(73 + (c & 1 ^ 1) + 2 * (b >> 3 & 1 ^ 1)) << 1
        c |= reader.bit(73 + (a >> 3 & 1 ^ 1) + 2 * (c & 1 ^ 1)) << 2
        c |= reader.bit(73 + (c >> 2 & 1 ^ 1) + 2 * (c >> 1 & 1 ^ 1)) << 3
        if hasColor, !isAlike {
            let l = hasLeft ? Int(quarters[leftAt] >> 4) : 0, t = hasTop ? Int(quarters[topAt] >> 4) : 0
            if reader.bit(77 + (l != 0 ? 1 : 0) + (t != 0 ? 2 : 0)) == 1 { c |= (1 + reader.bit(81 + (l == 2 ? 1 : 0) + (t == 2 ? 2 : 0))) << 4 }
        }
        return c
    }

    // MARK: - Motion

    /// Whether what is at a place in this block comes before another.
    @inline(__always) private func isDone(_ i: Int, _ j: Int, before x: Int, _ y: Int) -> Bool {
        @inline(__always) func z(_ i: Int, _ j: Int) -> Int { i & 1 | (j & 1) << 1 | (i & 2) << 1 | (j & 2) << 2 }
        return i < 4 && z(i, j) < z(x, y)
    }
    /// Where a piece is expected to have come from: like most of those around it.
    /// - Parameter shape: 1 for the upper or lower half of a block, 2 for the left or right one.
    mutating func guess(_ l: Int, _ place: Int8, _ i: Int, _ j: Int, _ w: Int, _ shape: Int) -> V {
        let k = l << 6, a = (k + cell(i - 1, j)) & 127, b = (k + cell(i, j - 1)) & 127
        var c = (k + cell(i + w, j - 1)) & 127
        if j == 0 ? places[c] == -2 : !isDone(i + w, j - 1, before: i, j) { c = (k + (isPaired && i == 0 && j > 0 ? cell(6, j) : cell(i - 1, j - 1))) & 127 }
        let pa = places[a], pb = places[b], pc = places[c]
        if shape == 1 { if j == 0 { if pb == place { return v[b] } } else if pa == place { return v[a] } }
        if shape == 2 { if i == 0 { if pa == place { return v[a] } } else if pc == place { return v[c] } }
        let same = (pa == place ? 1 : 0) + (pb == place ? 1 : 0) + (pc == place ? 1 : 0)
        if same == 1 { return pa == place ? v[a] : pb == place ? v[b] : v[c] }
        if pb == -2, pc == -2, pa != -2 { return v[a] }
        let p = v[a], q = v[b], r = v[c]
        @inline(__always) func middle(_ a: Int16, _ b: Int16, _ c: Int16) -> Int16 { max(min(a, b), min(max(a, b), c)) }
        return V(middle(p.x, q.x, r.x), middle(p.y, q.y, r.y))
    }
    mutating func fill(_ l: Int, _ i: Int, _ j: Int, _ w: Int, _ h: Int, _ m: V, _ place: Int8) {
        for r in j..<j + h { for q in i..<i + w { let c = (l << 6 + cell(q, r)) & 127; v[c] = m; places[c] = place } }
    }
    mutating func readPlace(_ l: Int, _ i: Int, _ j: Int) -> Int8? {
        let n = part!.counts[l] << (set > 0 ? 1 : 0), all = lists[set >> 6 + l].count
        if n == 1 { return 0 }
        guard isArithmetic else { let r = n == 2 ? bits.take(1) ^ 1 : bits.number(); return r < n && r < all ? Int8(r) : nil }
        var c = Int(isFar[(l << 6 + cell(i - 1, j)) & 127]) + 2 * Int(isFar[(l << 6 + cell(i, j - 1)) & 127]), r = 0
        while reader.bit(54 + c) == 1 { r += 1; c = c >> 2 + 4; if r >= 32 { return nil } }
        return r < n && r < all ? Int8(r) : nil
    }
    mutating func setFar(_ l: Int, _ i: Int, _ j: Int, _ w: Int, _ h: Int, _ v: Bool) { for r in j..<j + h { for q in i..<i + w { isFar[(l << 6 + cell(q, r)) & 127] = v ? 1 : 0 } } }
    /// How the motion of a piece differs from what was expected.
    mutating func readChange(_ l: Int, _ i: Int, _ j: Int, _ w: Int, _ h: Int) -> V {
        guard isArithmetic else { let a = bits.signedNumber(), b = bits.signedNumber(); return V(Int16(truncatingIfNeeded: a), Int16(truncatingIfNeeded: b)) }
        let a = change[cell(i - 1, j) & 63], b = change[cell(i, j - 1) & 63]
        var m = V.zero, size = SIMD2<UInt8>.zero
        for k in 0..<2 {
            let sum = Int(a[l * 2 + k]) + Int(b[l * 2 + k]), base = k == 0 ? 40 : 47
            if reader.bit(base + (sum > 2 ? 1 : 0) + (sum > 32 ? 1 : 0)) == 0 { continue }
            var n = 1, c = 3
            while n < 9, reader.bit(base + c) == 1 { n += 1; if c < 6 { c += 1 } }
            if n == 9 {
                var e = 3
                while e < 20, reader.even() == 1 { n += 1 << e; e += 1 }
                n += reader.even(e)
            }
            size[k] = UInt8(min(n, 127))
            m[k] = Int16(truncatingIfNeeded: reader.even() == 1 ? -n : n)
        }
        for r in j..<j + h { for q in i..<i + w { let c = cell(q, r) & 63; change[c][l * 2] = size[0]; change[c][l * 2 + 1] = size[1] } }
        return m
    }
    /// One piece of 16 by 16, or two halves.
    mutating func largeBlocks(_ kind: Int) -> Bool {
        // 1 for the first list, 2 for the second, 3 for both, for each half, and below how it is cut.
        let table: InlineArray<22, UInt8> = [0, 0x50, 0xA0, 0xF0, 0x51, 0x52, 0xA1, 0xA2, 0x91, 0x92, 0x61, 0x62, 0xD1, 0xD2, 0xE1, 0xE2, 0x71, 0x72, 0xB1, 0xB2, 0xF1, 0xF2]
        let e = isTwo ? Int(table[kind]) : [0x50, 0x51, 0x52][kind], shape = e & 15, n = shape == 0 ? 1 : 2, w = shape == 2 ? 2 : 4, h = shape == 1 ? 2 : 4
        if shape == 0 { flags[at] |= 16 }
        var found = InlineArray<4, Int8>(repeating: -1)
        for l in 0..<(isTwo ? 2 : 1) {
            for k in 0..<n {
                let i = shape == 2 ? k * 2 : 0, j = shape == 1 ? k * 2 : 0, isUsed = e >> (4 + 2 * k + l) & 1 == 1
                if isUsed { guard let p = readPlace(l, i, j) else { return false }; found[l * 2 + k] = p }
                setFar(l, i, j, w, h, found[l * 2 + k] > 0)
            }
        }
        for l in 0..<(isTwo ? 2 : 1) {
            for k in 0..<n {
                let i = shape == 2 ? k * 2 : 0, j = shape == 1 ? k * 2 : 0, p = found[l * 2 + k]
                var m = V.zero
                if p >= 0 { let g = guess(l, p, i, j, w, shape); m = g &+ readChange(l, i, j, w, h) }
                fill(l, i, j, w, h, m, p)
            }
        }
        return true
    }
    /// Four quarters, each of which can be cut again.
    mutating func quarterBlocks(_ isFirst: Bool, _ canHaveEights: inout Bool) -> Bool {
        var shapes = InlineArray<4, Int>(repeating: 0), uses = InlineArray<4, Int>(repeating: 1), found = InlineArray<8, Int8>(repeating: -1)
        for q in 0..<4 {
            var k = 0
            if isTwo {
                if isArithmetic {
                    if reader.bit(36) == 1 {
                        if reader.bit(37) == 0 { k = 1 + reader.bit(39) } else {
                            k = 3
                            var isDone = false
                            if reader.bit(38) == 1 { if reader.bit(39) == 1 { k = 11 + reader.bit(39); isDone = true } else { k += 4 } }
                            if !isDone { k += 2 * reader.bit(39); k += reader.bit(39) }
                        }
                    }
                } else { k = bits.number() }
                guard k < 13 else { return false }
                // 0 is one piece, 1 two halves above each other, 2 next to each other, 3 four quarters.
                shapes[q] = [0, 0, 0, 0, 1, 2, 1, 2, 1, 2, 3, 3, 3][k]; uses[q] = [0, 1, 2, 3, 1, 1, 2, 2, 3, 3, 1, 2, 3][k]
                if k == 0 { directs[at] |= 1 << UInt8(q); if !film.isDirectCoarse { canHaveEights = false } }
            } else {
                k = isArithmetic ? reader.bit(21) == 1 ? 0 : reader.bit(22) == 0 ? 1 : reader.bit(23) == 1 ? 2 : 3 : bits.number()
                guard k < 4 else { return false }
                shapes[q] = k
            }
            if shapes[q] != 0 { canHaveEights = false }
        }
        let isFound = (0..<4).reduce(0) { uses[$1] == 0 ? $0 | 1 << $1 : $0 }
        if isFound != 0 { direct(isFound); for q in 0..<4 where uses[q] == 0 { for l in 0..<2 { setFar(l, (q & 1) * 2, (q >> 1) * 2, 2, 2, false) } } }
        for l in 0..<(isTwo ? 2 : 1) {
            for q in 0..<4 where uses[q] != 0 {
                if uses[q] >> l & 1 == 1 { if isFirst { found[l * 4 + q] = 0 } else { guard let p = readPlace(l, (q & 1) * 2, (q >> 1) * 2) else { return false }; found[l * 4 + q] = p } }
                setFar(l, (q & 1) * 2, (q >> 1) * 2, 2, 2, found[l * 4 + q] > 0)
            }
        }
        for l in 0..<(isTwo ? 2 : 1) {
            for q in 0..<4 where uses[q] != 0 {
                let x = (q & 1) * 2, y = (q >> 1) * 2, p = found[l * 4 + q], s = shapes[q], w = s > 1 ? 1 : 2, h = s & 1 == 1 ? 1 : 2
                for j in stride(from: y, to: y + 2, by: h) {
                    for i in stride(from: x, to: x + 2, by: w) {
                        var m = V.zero
                        if p >= 0 { let g = guess(l, p, i, j, w, 0); m = g &+ readChange(l, i, j, w, h) }
                        fill(l, i, j, w, h, m, p)
                    }
                }
            }
        }
        return true
    }
    /// The motion of quarters that is found without reading any.
    /// - Parameter quarters: A bit for each.
    mutating func direct(_ quarters: Int) {
        if lists[set >> 6].isEmpty || lists[set >> 6 + 1].isEmpty { for l in 0..<2 { for q in 0..<4 where quarters >> q & 1 == 1 { fill(l, (q & 1) * 2, (q >> 1) * 2, 2, 2, .zero, -1) } }; return }
        let isSpatial = part!.isDirectSpatial, isCoarse = film.isDirectCoarse, n = isCoarse ? 1 : 2, w = 3 - n, row = wide &* 4
        var p = SIMD2<Int8>(0, 0), g = InlineArray<2, V>(repeating: .zero), isNowhere = false
        if isSpatial {
            for l in 0..<2 {
                let k = l &<< 6, a = places[(k &+ cell(-1, 0)) & 127], b = places[(k &+ cell(0, -1)) & 127]
                var c = places[(k &+ cell(4, -1)) & 127]
                if c == -2 { c = places[(k &+ cell(-1, -1)) & 127] }
                // The nearest one of those that are there.
                p[l] = Int8(bitPattern: min(UInt8(bitPattern: max(a, -1)), UInt8(bitPattern: max(b, -1)), UInt8(bitPattern: max(c, -1))))
                if p[l] >= 0 { g[l] = guess(l, p[l], 0, 0, 4, 0) }
            }
            isNowhere = p[0] < 0 && p[1] < 0
            if isNowhere { p = .zero }
            // Mostly it doesn't matter what the other picture had.
            if quarters == 15, isNowhere || (p[0] != 0 || g[0] == .zero) && (p[1] != 0 || g[1] == .zero) {
                flags[at] |= 16
                for l in 0..<2 { fill(l, 0, 0, 4, 4, g[l], p[l]) }
                return
            }
        }
        let other = lists[set >> 6 + 1][0]
        let there = film.isMixed ? sameMotion(other) : SameMotion(frame: other.frame, rows: SIMD2(y, y), small: SIMD2(0, 3))
        let k = there.frame.layout.band(there.rows[0] * 16), first = k * layout.high / 16, _ = see(there.frame, k), motion = motionThere, vectors = motion.vectors.span, places = motion.places.span
        // Where the same place of the other picture came from.
        let corner = (y &- first) &* 4 &* row &+ x &* 4, half = (y &- first) &* 4 &* wide &+ x &* 2, all = places.count / 8
        let halfRows = there.rows, small = there.small
        @inline(__always) func then(_ i: Int, _ j: Int) -> (vector: V, place: Int, at: Int) {
            let a = isCoarse ? i / 2 &* 3 : i, r = (halfRows[j &>> 1] &- y) &* 4, b = isCoarse ? r &+ small[j &>> 1] : j
            let v = corner &+ b &* row &+ a, p = half &+ (isCoarse ? b &>> 1 : j / 2) &* wide &* 2 &+ i / 2
            return places[p] >= 0 ? (vectors[v], Int(places[p]), p) : (vectors[v &+ all &* 16], Int(places[p &+ all &* 4]), p &+ all &* 4)
        }
        guard isSpatial else {
            for q in 0..<4 where quarters >> q & 1 == 1 {
                for k in 0..<n * n {
                    let i = (q & 1) * 2 + k % n, j = (q >> 1) * 2 + k / n, (still, place, at) = then(i, j), (m, picture) = there.seen(still, motion.pictures[at], self.half ?? own)
                    let p = place < 0 ? 0 : lists[set >> 6].firstIndex { $0.frame.number == picture } ?? 0, r = lists[set >> 6][p]
                    let d = min(max(other.frame.order - r.frame.order, -128), 127), e = min(max(orders[set >> 7] - r.frame.order, -128), 127)
                    var a = m, b = V.zero
                    if place < 0 { a = .zero } else if !r.isLong, d != 0 {
                        let s = min(max((e * ((16384 + abs(d / 2)) / d) + 32) >> 6, -1024), 1023)
                        a = V(Int16(truncatingIfNeeded: (s * Int(m.x) + 128) >> 8), Int16(truncatingIfNeeded: (s * Int(m.y) + 128) >> 8))
                        b = a &- m
                    }
                    fill(0, i, j, w, w, a, Int8(p)); fill(1, i, j, w, w, b, 0)
                }
            }
            return
        }
        // What doesn't move there doesn't move here either.
        var still = 0
        if !isNowhere, !other.isLong, p[0] == 0 && g[0] != .zero || p[1] == 0 && g[1] != .zero {
            for q in 0..<4 where quarters >> q & 1 == 1 {
                for k in 0..<n * n { let (m, place, _) = then((q & 1) * 2 + k % n, (q >> 1) * 2 + k / n); if place == 0, m.x &+ 1 >= 0, m.x < 2, m.y &+ 1 >= 0, m.y < 2 { still |= 1 << (q * 4 + k) } }
            }
        }
        if quarters == 15, still == 0 || isCoarse && still == 0x1111 {
            flags[at] |= 16
            for l in 0..<2 { fill(l, 0, 0, 4, 4, still != 0 && p[l] == 0 ? .zero : g[l], p[l]) }
            return
        }
        for q in 0..<4 where quarters >> q & 1 == 1 {
            for k in 0..<n * n { for l in 0..<2 { fill(l, (q & 1) * 2 + k % n, (q >> 1) * 2 + k / n, w, w, still >> (q * 4 + k) & 1 == 1 && p[l] == 0 ? .zero : g[l], p[l]) } }
        }
    }

    // MARK: - Numbers

    /// Reads the numbers of a block and makes its pixels.
    mutating func rest(_ parts: Int, _ whole: Int, _ hasEights: Bool) -> Bool {
        quarters[at] = UInt8(parts)
        if parts != 0 || whole >= 0 {
            var d = 0
            if isArithmetic {
                var c = lastChange != 0 ? 1 : 0
                while reader.bit(60 + c) == 1 { c = 2 + c >> 1; d += 1; if d > 2 * steps { return false } }
                d = d & 1 == 1 ? (d + 1) >> 1 : -(d >> 1)
                lastChange = d
            } else { d = bits.signedNumber() }
            let steps = 52 + 6 * (bits(0) - 8)
            if abs(d) > steps { return false }
            scale = (scale + d + 2 * steps) % steps; isExact = film.canBeExact && scale == 0
            beginCounts()
            guard readNumbers(parts, whole >= 0, hasEights) else { return false }
            keepCounts()
        } else { lastChange = 0; keepCounts(isEmpty: true) }
        scales[at] = UInt8(scale)
        isMoving = !kinds[at].isIntra; toMake = (parts, whole, hasEights)
        return true
    }
    /// How coarse the numbers of a colour are.
    /// - Parameter scale: The same for brightness, if it isn't that of this block.
    mutating func colorScale(_ c: Int, _ scale: Int? = nil) -> Int {
        let q = min((scale ?? self.scale) - 6 * (bits(0) - 8) + look!.colorOffsets[c], 51), more = 6 * (bits(1) - 8)
        return q < 0 ? max(q + more, 0) : Int(H264Tables.colorScale[q]) + more
    }

    mutating func readNumbers(_ parts: Int, _ isWhole: Bool, _ hasEights: Bool) -> Bool {
        for i in 0..<64 { isMean[i] = 0 }
        if isAlike, hasEights, isArithmetic { forgetFours() }
        guard readBright(0, parts, isWhole, hasEights) else { return false }
        if isAlike { guard readBright(1, parts, isWhole, hasEights), readBright(2, parts, isWhole, hasEights) else { return false } }
        guard parts >> 4 != 0 else { return !isArithmetic || !reader.isShort }
        let isIntra = kinds[at].isIntra, total = across * down, exact = isExact ? 2 : 0
        for c in 0..<2 {
            var n = 0
            if isArithmetic {
                let missing = isIntra ? 1 : 0, f = UInt8(2 << c)
                if reader.bit(97 + (hasLeft ? flags[leftAt] & f != 0 ? 1 : 0 : missing) + 2 * (hasTop ? flags[topAt] & f != 0 ? 1 : 0 : missing)) == 1 { flags[at] |= f; n = arithmetic(3, 16 + c * 16, total, 0, total == 4 ? 5 : 6) }
            } else { n = plainNumbers(-1, total, 16 + c * 16, 0, total == 4 ? 5 : 6, 1); if n < 0 { return false } }
            if n > 0 { spreadColor(c, isIntra) }
        }
        if parts >> 5 != 0 {
            for c in 0..<2 {
                let f = (((isIntra ? 1 : 4) + c) * steps + colorScale(c)) * 16
                for k in 0..<total {
                    let p = 64 + c * 64 + cell(k & 1, k >> 1), b = 256 + c * 256 + k * 16, l = count[(p - 1) & 255], t = count[(p - 8) & 255], missing = isIntra ? 1 : 0
                    var n = 0
                    if isArithmetic {
                        if reader.bit(101 + (l == 64 ? missing : l > 0 ? 1 : 0) + 2 * (t == 64 ? missing : t > 0 ? 1 : 0)) == 1 { n = arithmetic(4, b, 15, f, 1 + exact) }
                    } else { n = plainNumbers(expected(p), 15, b, f, 1 + exact, 1) }
                    if n < 0 { return false }
                    count[p & 255] = UInt8(n)
                    if n > 0 { isMean[16 + c * 16 + k] = 2 }
                }
            }
        }
        return !isArithmetic || !reader.isShort
    }
    /// Reads the numbers for brightness, or for a colour that is coded in the same way.
    mutating func readBright(_ p: Int, _ parts: Int, _ isWhole: Bool, _ hasEights: Bool) -> Bool {
        let isIntra = kinds[at].isIntra, scale = p == 0 ? scale : colorScale(p - 1), near = p << 6, own = p << 8, more = p * 375, exact = isExact ? 2 : 0
        var isNumbered: UInt16 = 0
        if isWhole {
            var n = 0
            if isArithmetic {
                let f: UInt8 = 1 << UInt8(p)
                if reader.bit(85 + more + (hasLeft ? flags[leftAt] & f != 0 ? 1 : 0 : 1) + 2 * (hasTop ? flags[topAt] & f != 0 ? 1 : 0 : 1)) == 1 { flags[at] |= f; n = arithmetic(0, p * 16, 16, 0, 0, more) }
            } else { n = plainNumbers(expected(near + cell(0, 0)), 16, p * 16, 0, 0, 1); if n < 0 { return false } }
            if n > 0 { spread(scale, p) }
        }
        let f4 = ((isIntra ? p : 3 + p) * steps + scale) * 16, f8 = ((isIntra ? 0 : 1) + 2 * p) * steps * 64 + scale * 64
        for q in 0..<4 where parts >> q & 1 == 1 {
            let x = (q & 1) * 2, y = (q >> 1) * 2
            if hasEights {
                var n = 0
                if isArithmetic {
                    // Only with as many colours as pixels is there a question whether there are any.
                    if !isAlike || reader.bit(1210 + p * 4 + isThere(near + cell(x - 1, y), isIntra) + 2 * isThere(near + cell(x, y - 1), isIntra)) == 1 { n = arithmetic(5, own + q * 64, 64, f8, 2 + exact, more) }
                    for j in 0..<2 { for i in 0..<2 { count[(near + cell(x + i, y + j)) & 255] = UInt8(min(n, 16)) } }
                } else {
                    for k in 0..<4 {
                        let c = near + cell(x + k & 1, y + k >> 1), m = plainNumbers(expected(c), 16, (own + q * 64) | k << 12, f8, 2 + exact, 4)
                        if m < 0 { return false }
                        count[c & 255] = UInt8(m); n += m
                    }
                }
                if n > 0 { isNumbered |= 0x33 << UInt16(x + y * 4) }
                continue
            }
            for k in 0..<4 {
                let i = x + k & 1, j = y + k >> 1, c = near + cell(i, j), b = own + (q * 4 + k) * 16
                var n = 0
                if isArithmetic {
                    if reader.bit(85 + more + (isWhole ? 4 : 8) + isThere(c - 1, isIntra) + 2 * isThere(c - 8, isIntra)) == 1 { n = arithmetic(isWhole ? 1 : 2, b, isWhole ? 15 : 16, f4, 1 + exact, more) }
                } else { n = plainNumbers(expected(c), isWhole ? 15 : 16, b, f4, 1 + exact, 1) }
                if n < 0 { return false }
                count[c & 255] = UInt8(n)
                if n > 0 { isNumbered |= 1 << UInt16(i + j * 4) }
            }
        }
        if p == 0 { numbered[at] = isNumbered } else { numberedColors[p - 1] = isNumbered }
        return true
    }
    /// 1 if the small block in a cell has numbers, or if it isn't there and this block is made from what is around it.
    @inline(__always) mutating func isThere(_ c: Int, _ isIntra: Bool) -> Int { let n = count[c & 255]; return n == 64 ? isIntra ? 1 : 0 : n > 0 ? 1 : 0 }
    /// For whether 8 by 8 frequencies have numbers, blocks around this one that have only 4 by 4 don't count.
    private mutating func forgetFours() {
        let isIntra = kinds[at].isIntra, wasIntra = look!.isMisread
        @inline(__always) func forget(_ c: Int, _ other: Int) {
            if flags[other] & 8 != 0 { return }
            let v: UInt8 = (wasIntra ? isIntra : kinds[other] == .plain) ? 64 : 0
            for p in 0..<3 { count[(p * 64 + c) & 255] = v == 64 && !isIntra ? 1 : v }
        }
        for i in 0..<4 {
            if hasTop { forget(cell(i, -1), topAt) }
            if hasLeft { forget(cell(-1, i), isPaired ? leftRows[i] * wide + x - 1 : leftAt) }
        }
    }
    /// The means of the small blocks of a colour were made into frequencies once more, of which there are four or eight.
    mutating func spreadColor(_ c: Int, _ isIntra: Bool) {
        let k = 16 + c * 16, total = across * down, a = means[k], b = means[k + 1], d = means[k + 2], e = means[k + 3]
        if isExact {} else if total == 4 {
            let f = factors4[(((isIntra ? 1 : 4) + c) * steps + colorScale(c)) * 16]
            means[k] = ((a &+ b &+ d &+ e) &* f) &>> 5; means[k + 1] = ((a &- b &+ d &- e) &* f) &>> 5
            means[k + 2] = ((a &+ b &- d &- e) &* f) &>> 5; means[k + 3] = ((a &- b &- d &+ e) &* f) &>> 5
        } else {
            // Those of eight are a bit coarser.
            let f = factors4[(((isIntra ? 1 : 4) + c) * steps + colorScale(c) + 3) * 16]
            for i in 0..<2 {
                let a = means[k + i], b = means[k + 2 + i], d = means[k + 4 + i], e = means[k + 6 + i]
                means[k + i] = a &+ b &+ d &+ e; means[k + 2 + i] = a &+ b &- d &- e; means[k + 4 + i] = a &- b &- d &+ e; means[k + 6 + i] = a &- b &+ d &- e
            }
            for j in 0..<4 { let a = means[k + 2 * j], b = means[k + 2 * j + 1]; means[k + 2 * j] = ((a &+ b) &* f &+ 32) &>> 6; means[k + 2 * j + 1] = ((a &- b) &* f &+ 32) &>> 6 }
        }
        for i in 0..<total { numbers[(256 + c * 256 + i * 16) & 1023] = N.Wave(truncatingIfNeeded: means[k + i]); isMean[k + i] = 1; means[k + i] = 0 }
    }
    /// The same for those of 16 small blocks.
    mutating func spread(_ scale: Int, _ p: Int = 0) {
        let f = factors4[(p * steps + scale) * 16], m = p * 16
        if !isExact {
            for i in 0..<4 {
                let i = m + i * 4, a = means[i], b = means[i + 1], c = means[i + 2], d = means[i + 3]
                means[i] = a &+ b &+ c &+ d; means[i + 1] = a &+ b &- c &- d; means[i + 2] = a &- b &- c &+ d; means[i + 3] = a &- b &+ c &- d
            }
        }
        for i in 0..<4 {
            let a = means[m + i], b = means[m + i + 4], c = means[m + i + 8], d = means[m + i + 12]
            let r = isExact ? SIMD4(a, b, c, d) : (SIMD4(a &+ b &+ c &+ d, a &+ b &- c &- d, a &- b &- c &+ d, a &- b &+ c &- d) &* f &+ 32) &>> 6
            for j in 0..<4 {
                let k = i & 1 | (j & 1) << 1 | (i & 2) << 1 | (j & 2) << 2
                numbers[(p * 256 + k * 16) & 1023] = N.Wave(truncatingIfNeeded: r[j]); isMean[m + k] = 1
            }
        }
        for i in 0..<16 { means[m + i] = 0 }
    }
    /// How many numbers the small block in a cell is expected to have.
    mutating func expected(_ c: Int) -> Int {
        let l = Int(count[(c - 1) & 255]), t = Int(count[(c - 8) & 255])
        return l < 64 && t < 64 ? (l + t + 1) >> 1 : l < 64 ? l : t < 64 ? t : 0
    }
    /// Puts a number where it belongs.
    /// - Parameter mode: 0 for a mean in a block, 1 for 4 by 4 and 2 for 8 by 8 frequencies, which are multiplied, 3 and 4 for the same as they are, 5
    ///   and 6 for the means of a colour with four or eight.
    @inline(__always) mutating func put(_ v: Int32, _ i: Int, _ base: Int, _ factors: Int, _ mode: Int) {
        switch mode {
        case 0: means[(base &+ Int(zigzag4[i & 15])) & 63] = v
        case 1: let k = Int(zigzag4[i & 15]); numbers[(base &+ k) & 1023] = N.Wave(truncatingIfNeeded: (v &* factors4[factors &+ k] &+ 8) &>> 4)
        case 2: let k = Int(zigzag8[i & 63]); numbers[(base &+ k) & 1023] = N.Wave(truncatingIfNeeded: (v &* factors8[factors &+ k] &+ 32) &>> 6)
        case 3: numbers[(base &+ Int(zigzag4[i & 15])) & 1023] = N.Wave(truncatingIfNeeded: v)
        case 4: numbers[(base &+ Int(zigzag8[i & 63])) & 1023] = N.Wave(truncatingIfNeeded: v)
        case 5: means[(base &+ i) & 63] = v
        // The way through eight: 0, 2, 1, 5, 3, 6, 4, 7 is what they have in rows of two.
        default: means[(base &+ (0x7_5_3_6_4_1_2_0 as Int) &>> (4 &* i) & 7) & 63] = v
        }
    }
    /// The numbers of a small block, of one of six kinds.
    /// - Parameter more: How much further what says how likely they are is for a colour that is coded as brightness is.
    mutating func arithmetic(_ kind: Int, _ base: Int, _ n: Int, _ factors: Int, _ mode: Int, _ more: Int = 0) -> Int {
        let place = [105, 120, 134, 149, 152, 402, 277, 292, 306, 321, 324, 436][isCut ? kind + 6 : kind] + more, last = [166, 181, 195, 210, 213, 417, 338, 353, 367, 382, 385, 451][isCut ? kind + 6 : kind] + more, size = [227, 237, 247, 257, 266, 426][kind] + more
        let most = kind == 3 ? 3 : 4, first = n == 15 ? 1 : 0, k: Int
        if n == 64 || n == 8 {
            var place8 = place8, last8 = last8
            if n == 8 { for i in 0..<8 { place8[i] = UInt8(min(i / 2, 2)); last8[i] = place8[i] } }
            let (a, b) = (place8, last8)
            k = reader.numbers(n, at: place, last, size, most: most, &found, &values) { (Int(a[$0 & 63]), Int(b[$0 & 63])) }
        } else { k = reader.numbers(n, at: place, last, size, most: most, &found, &values) { ($0, $0) } }
        // Asked once rather than for each number.
        switch mode {
        case 1: for i in 0..<k { put(values[i & 63], Int(found[i & 63]) &+ first, base, factors, 1) }
        case 2: for i in 0..<k { put(values[i & 63], Int(found[i & 63]), base, factors, 2) }
        default: for i in 0..<k { put(values[i & 63], Int(found[i & 63]) &+ first, base, factors, mode) }
        }
        return k
    }

    /// The same for films that don't learn how likely things are.
    /// - Parameters:
    ///   - near: How many numbers are expected, or -1 for the means of colours.
    ///   - base: Where they are, and above that, which of four parts of 8 by 8 pixels these are.
    mutating func plainNumbers(_ near: Int, _ n: Int, _ base: Int, _ factors: Int, _ mode: Int, _ step: Int) -> Int {
        let shift = base >> 12, base = base & 4095
        let kind = near < 0 ? n == 8 ? 5 : 4 : near < 2 ? 0 : near < 4 ? 1 : near < 8 ? 2 : 3
        let code = PlainCodes.shared.counts[kind].next(&bits)
        if code < 0 { return -1 }
        let total = code >> 2, ones = code & 3
        if total == 0 { return 0 }
        if total > n { return -1 }
        var levels = InlineArray<16, Int32>(repeating: 0), size = total > 10 && ones < 3 ? 1 : 0
        for i in 0..<total {
            if i < ones { levels[i] = bits.flag() ? -1 : 1; continue }
            let zeros = bits.ahead.leadingZeroBitCount
            if zeros > 28 { return -1 }
            bits.skip(zeros + 1)
            var v = min(15, zeros) << size
            let more = zeros == 14 && size == 0 ? 4 : zeros >= 15 ? zeros - 3 : size
            if more > 0 { v += bits.take(more) }
            if zeros >= 15, size == 0 { v += 15 }
            if zeros >= 16 { v += 1 << (zeros - 3) - 4096 }
            if i == ones, ones < 3 { v += 2 }
            levels[i] = Int32(truncatingIfNeeded: v & 1 == 0 ? (v + 2) >> 1 : (-v - 1) >> 1)
            if size == 0 { size = 1 }
            if levels[i].magnitude > 3 << UInt32(size - 1), size < 6 { size += 1 }
        }
        var left = 0
        if total < n {
            left = near < 0 ? (n == 8 ? PlainCodes.shared.eightZeros[total] : PlainCodes.shared.colorZeros[total]).next(&bits) : PlainCodes.shared.zeros[total].next(&bits)
            if left < 0 || left + total > n { return -1 }
        }
        var i = total + left - 1
        let first = n == 15 ? 1 : 0
        for k in 0..<total {
            put(levels[k], step == 1 ? i + first : i * 4 + shift, base, factors, mode)
            if left > 0, k < total - 1 {
                let r = PlainCodes.shared.runs[min(left, 7)].next(&bits)
                if r < 0 || r > left { return -1 }
                left -= r; i -= r
            }
            i -= 1
        }
        return total
    }

    // MARK: - Pixels

    /// A block that is written down pixel by pixel.
    mutating func plain() -> Bool {
        kinds[at] = .plain
        var i = 0
        if isArithmetic { i = reader.byte } else { bits.align(); i = bits.position / 8 }
        var d = FilmBits(isArithmetic ? reader.data : bits.data, at: i * 8)
        guard i + (256 * bits(0) + (hasColor ? 32 * across * down * bits(1) : 0)) / 8 <= d.data.count else { return false }
        for c in 0..<(hasColor ? 3 : 1) {
            let first = c == 0 ? brightAt : colorAt, s = c == 0 ? step : colorStep, n = bits(c)
            for r in 0..<(c == 0 ? 16 : 4 * down) { for k in 0..<(c == 0 ? 16 : 4 * across) { planes[c][first + r * s + k] = N(truncatingIfNeeded: d.take(n)) } }
        }
        if isArithmetic { reader.start(at: d.position / 8) } else { bits.position = d.position }
        for c in 0..<3 { for j in 0..<4 { for k in 0..<4 { count[(c * 64 + cell(k, j)) & 255] = 16 } } }
        keepCounts(); keepNoMotion()
        if part!.kind != .whole { forgetMotion() }
        flags[at] = 7; quarters[at] = 0x2F; scales[at] = 0; numbered[at] = 0xFFFF; lastChange = 0
        return true
    }

    /// Takes the pixels from where they were in other pictures.
    mutating func move() {
        if flags[at] & 16 != 0 { return piece(0, 0, 4, 4) }
        for q in 0..<4 {
            let i = (q & 1) * 2, j = (q >> 1) * 2
            var isOne = true
            for l in 0..<(isTwo ? 2 : 1) { let k = l << 6 + cell(i, j), m = v[k & 127]; if v[(k + 1) & 127] != m || v[(k + 8) & 127] != m || v[(k + 9) & 127] != m { isOne = false } }
            if isOne { piece(i, j, 2, 2) } else { for k in 0..<4 { piece(i + k & 1, j + k >> 1, 1, 1) } }
        }
    }
    mutating func piece(_ i: Int, _ j: Int, _ w: Int, _ h: Int) {
        let a = places[cell(i, j) & 127], b = isTwo ? places[(64 + cell(i, j)) & 127] : -1, m = v[cell(i, j) & 127], o = v[(64 + cell(i, j)) & 127]
        let px = x * 16 + i * 4, py = line + j * 4, bright = brightAt + j * 4 * step + i * 4, color = colorAt + j * down * colorStep + i * across, s = set >> 6
        guard a >= 0 || b >= 0, a < lists[s].count, b < lists[s + 1].count else {
            // It comes from nowhere, which only happens in damaged films.
            for c in 0..<3 {
                let l = layout.fewer(c), pw = w * 4 >> l.x, first = c == 0 ? bright : color, s = c == 0 ? step : colorStep
                for k in 0..<pw * (h * 4 >> l.y) { planes[c][first + k / pw * s + k % pw] = c == 0 ? 0 : 1 << N(bits(1) - 1) }
            }
            return
        }
        let isBetween = isBetween && a >= 0 && b >= 0
        let share = isBetween ? between[betweenAt[set >> 7] + Int(a) * lists[s + 1].count + Int(b)] : 0x7FFF, isBoth = a >= 0 && b >= 0, wa = Int(a) >> (set > 0 ? 1 : 0), wb = Int(b) >> (set > 0 ? 1 : 0)
        // The colours of the lower half are between those of the upper one, which is a quarter of their lines away.
        @inline(__always) func shifted(_ m: V, _ n: Int) -> V { m &+ V(0, Int16(truncatingIfNeeded: 2 &* (own &- Int(numbersOfPictures[n] & 3) &+ 1))) }
        let isShifted = isCut && film.colorKind == 1, ma = isShifted && a >= 0 ? shifted(m, set + Int(a)) : m, ob = isShifted && b >= 0 ? shifted(o, set + 64 + Int(b)) : o
        for c in 0..<(hasColor ? 3 : 1) {
            let m = c == 0 ? m : ma, o = c == 0 ? o : ob, f = layout.fewer(c), n = h * 4 >> f.y, shift = c == 0 ? weightShifts[0] : weightShifts[1], depth = bits(c)
            if a >= 0 { let (i, at) = place(set + Int(a), c, px, py, m, n); Self.fetch(pixels[i], c, at, layout, m, n, depth, &rows) }
            if b >= 0 { let (i, at) = place(set + 64 + Int(b), c, px, py, o, n); if isBoth { Self.fetch(pixels[i], c, at, layout, o, n, depth, &rows2) } else { Self.fetch(pixels[i], c, at, layout, o, n, depth, &rows) } }
            // Films often give weights to some pictures only, and the others have such that change nothing.
            if isBoth {
                if isWeighed, !weights[0][wa].isPlain(c, shift) || !weights[1][wb].isPlain(c, shift) { N.weigh(&rows, &rows2, n, weights[0][wa].all[c], weights[1][wb].all[c], shift, depth) }
                else if isBetween, !isWeighed, share != 0x7FFF, share >> 2 != 32, share >> 2 >= -64, share >> 2 <= 128 { N.weigh(&rows, &rows2, n, Weight(factor: 64 - share >> 2), Weight(factor: share >> 2), 5, depth) }
                else { N.mix(&rows, &rows2, n) }
            } else if isWeighed, a >= 0 ? !weights[0][wa].isPlain(c, shift) : !weights[1][wb].isPlain(c, shift) { N.weigh(&rows, n, a >= 0 ? weights[0][wa].all[c] : weights[1][wb].all[c], shift, depth) }
            N.store(&rows, &planes[c], c == 0 ? bright : color, c == 0 ? step : colorStep, w * 4 >> f.x, n)
        }
    }
    /// Where a piece comes from: in which band of a picture in the lists, and where in that.
    /// - Parameter h: How many rows it has in this plane.
    mutating func place(_ n: Int, _ c: Int, _ px: Int, _ py: Int, _ m: V, _ h: Int) -> (band: Int, at: Int) {
        // Farther outside than this, all pixels are the same.
        let l = source, x: Int, y: Int, k: Int
        if c == 0 || isAlike { x = min(max(px &+ Int(m.x) &>> 2, -20), l.width &+ 3); y = min(max(py &+ Int(m.y) &>> 2, -20), l.height &+ 3); k = l.band(y &+ h &+ 2) }
        else {
            let d = l.fewer.y
            x = min(max(px / 2 &+ Int(m.x) &>> 3, -9), l.width / 2 &+ 1); y = min(max(py &>> d &+ Int(m.y) &>> (2 &+ d), -9 &<< (1 &- d)), l.height &>> d &+ 1); k = l.band((y &+ h) &<< d)
        }
        let i = n &* layout.count &+ k
        if pixels[i].isEmpty { pixels[i] = N.numbers(lists[n &>> 6][n & 63].frame.band(k)) }
        return (i, l.start(c, k) &+ y &* (c == 0 ? l.stride : l.colorStride) &+ x)
    }
    @inline(__always) private static func fetch(_ p: borrowing [N], _ c: Int, _ at: Int, _ l: PictureLayout, _ m: V, _ h: Int, _ bits: Int, _ out: inout Rows) {
        if c == 0 || l.fewer.x == 0 { N.bright(p.span.bytes, at, c == 0 ? l.stride : l.colorStride, Int(m.x) & 3, Int(m.y) & 3, h, bits, &out) }
        else { N.color(p.span.bytes, at, l.colorStride, Int(m.x) & 7, l.fewer.y == 1 ? Int(m.y) & 7 : (Int(m.y) & 3) &* 2, h, bits, &out) }
    }

    /// The way in which pixels are guessed, or their mean if what that needs isn't there, which only happens in damaged films.
    @inline(__always) private static func way(_ k: Int, _ left: Bool, _ top: Bool, _ corner: Bool) -> Int {
        switch k { case 0, 3, 7: top ? k : 2; case 1, 8: left ? k : 2; case 4, 5, 6: left && top && corner ? k : 2; default: k }
    }
    /// The same for whole blocks, of which the last kind is a slope.
    @inline(__always) private static func wholeWay(_ k: Int, _ left: Bool, _ top: Bool, _ corner: Bool) -> Int { k == 3 ? left && top && corner ? 3 : 2 : way(k, left, top, corner) }

    /// What there is around a block that it can be guessed from.
    struct Around {
        var left: Bool, top: Bool, corner: Bool, right: Bool
        /// The same as `left`, for the lower half of the block.
        var below: Bool? = nil
    }
    /// The same for a small one in it.
    @inline(__always) func around(_ i: Int, _ j: Int, _ a: Around) -> Around {
        let below = a.below ?? a.left
        return Around(left: i > 0 || (j < 2 ? a.left : below), top: j > 0 || a.top, corner: i > 0 && j > 0 || i > 0 && a.top || j > 0 && (j < 3 ? a.left : below) || i + j == 0 && a.corner,
               right: j == 0 ? i < 3 ? a.top : a.right : isDone(i + 1, j - 1, before: i, j))
    }
    /// Guesses pixels from around the block, if it needs that, and adds what was read.
    mutating func make(_ parts: Int, _ whole: Int, _ hasEights: Bool) {
        let kind = kinds[at]
        // Blocks that were made from other pictures can be out of bounds for those that weren't.
        let isAlone = look!.isIntraAlone && kind.isIntra
        let (left, below) = !isAlone || !hasLeft ? (hasLeft, hasLeft) : isPaired ? leftIsIntra() : (kinds[leftAt].isIntra, kinds[leftAt].isIntra), top = hasTop && (!isAlone || kinds[topAt].isIntra)
        let corner = hasCorner && (!isAlone || kinds[cornerAt].isIntra), right = hasRight && (!isAlone || kinds[rightAt].isIntra)
        let around = Around(left: left, top: top, corner: corner, right: right, below: below)
        makeBright(0, parts, whole, hasEights, around, numbered[at])
        guard hasColor else { return }
        if isAlike { makeBright(1, parts, whole, hasEights, around, numberedColors[0]); makeBright(2, parts, whole, hasEights, around, numberedColors[1]); numberedColors = .zero; return }
        let t = colorStep, w = 4 * across, h = 4 * down, depth = bits(1)
        var how = Blocks.Following.none
        if kind.isIntra {
            let k = Self.wholeWay([2, 1, 0, 3][Int(colorKinds[at])], left && below, top, corner)
            for c in 1..<3 { Blocks.whole(&planes[c], colorAt, t, w, h, k, left, top, below: below, isColor: true, depth) }
            if isExact, k < 2 { how = k == 0 ? .down : .across }
        }
        guard parts >> 4 != 0 else { return }
        for c in 1..<3 {
            for k in 0..<across * down where isMean[c * 16 + k] != 0 || how != .none {
                let b = c * 256 + k * 16, a = colorAt + (k >> 1) * 4 * t + (k & 1) * 4, isFlat = isMean[c * 16 + k] == 1, v = Int(numbers[b])
                isMean[c * 16 + k] = 0
                if isExact { Blocks.addExact(&numbers, b, 4, &planes[c], a, t, how, keepsFirst: false) }
                else if isFlat { numbers[b] = 0; if v != 0 { Blocks.addFlat(v, &planes[c], a, t, depth) } }
                else { Blocks.add4(&numbers, b, &planes[c], a, t, depth) }
            }
        }
    }
    /// The same for brightness, or for a colour that is coded in the same way.
    private mutating func makeBright(_ c: Int, _ parts: Int, _ whole: Int, _ hasEights: Bool, _ o: Around, _ numbered: UInt16) {
        let p = c == 0 ? brightAt : colorAt, s = c == 0 ? step : colorStep, kind = kinds[at], depth = bits(c), left = o.left, below = o.below ?? o.left, top = o.top
        var how = Blocks.Following.none
        if whole >= 0 {
            let k = Self.wholeWay(whole, left && below, top, o.corner)
            Blocks.whole(&planes[c], p, s, 16, 16, k, left && below, top, depth)
            if isExact, k < 2 { how = k == 0 ? .down : .across }
        }
        if kind == .middle || hasEights {
            for q in 0..<4 {
                let i = (q & 1) * 8, j = (q >> 1) * 8, a = p + j * s + i
                var k = 2
                if kind == .middle {
                    let l = i > 0 || (j == 0 ? left : below), t = j > 0 || top, d = i > 0 && j > 0 || i > 0 && top || j > 0 && left || i + j == 0 && o.corner
                    k = Self.way(Int(direction[cell(i / 4, j / 4) & 63]), l, t, d)
                    Blocks.small(&planes[c], a, s, 8, k, l, t, d, q == 0 ? top : q == 1 ? o.right : q == 2, depth)
                }
                // Early films of x264 don't soften what is around, whether something is added or not.
                if numbered >> UInt16(i / 4 + j) & 1 == 0, !isExact || !look!.isMisread { continue }
                if isExact { Blocks.addExact(&numbers, c * 256 + q * 64, 8, &planes[c], a, s, k == 0 ? .down : k == 1 ? .across : .none, keepsFirst: !look!.isMisread) }
                else { N.add8(&numbers, c * 256 + q * 64, &planes[c], a, s, depth) }
            }
        } else if kind == .small || parts & 15 != 0 || whole >= 0 {
            for k in 0..<16 {
                let i = k & 1 | k >> 1 & 2, j = k >> 1 & 1 | k >> 2 & 2, a = p + j * 4 * s + i * 4, b = c * 256 + k * 16
                if kind == .small {
                    let o = around(i, j, o), d = Self.way(Int(direction[cell(i, j) & 63]), o.left, o.top, o.corner)
                    Blocks.small(&planes[c], a, s, 4, d, o.left, o.top, o.corner, o.right, depth)
                    how = isExact && d < 2 ? d == 0 ? .down : .across : .none
                }
                if isExact { Blocks.addExact(&numbers, b, 4, &planes[c], a, s, how, keepsFirst: false) }
                else if numbered >> UInt16(i + j * 4) & 1 != 0 { Blocks.add4(&numbers, b, &planes[c], a, s, depth) }
                else if isMean[(c * 16 + k) & 63] == 1 { let v = Int(numbers[b & 1023]); numbers[b & 1023] = 0; if v != 0 { Blocks.addFlat(v, &planes[c], a, s, depth) } }
            }
            if whole >= 0 { for k in 0..<16 { isMean[c * 16 + k] = 0 } }
        }
    }
}

/// Codes for numbers of films that don't learn.
struct PlainCodes: Sendable {
    static let shared = PlainCodes()
    /// How many numbers there are, times 4, and how many of the last are 1 or -1: for four kinds of blocks, then for four and for eight means of colours.
    let counts: [FilmCodes], zeros: [FilmCodes], colorZeros: [FilmCodes], eightZeros: [FilmCodes], runs: [FilmCodes]
    init() {
        func codes(_ t: [UInt16], _ r: Range<Int>, _ width: Int) -> FilmCodes { FilmCodes(Codes(r.map { (UInt32(t[$0] & 255), Int(t[$0] >> 8)) }, width: width)) }
        counts = (0..<6).map { codes(H264Tables.counts, $0 * 68..<$0 * 68 + 68, 8) }
        zeros = (0..<16).map { codes(H264Tables.zeros, $0 * 16..<$0 * 16 + 16, 9) }
        colorZeros = (0..<4).map { codes(H264Tables.colorZeros, $0 * 4..<$0 * 4 + 4, 3) }
        eightZeros = (0..<8).map { codes(H264Tables.eightZeros, $0 * 8..<$0 * 8 + 8, 5) }
        runs = (0..<8).map { codes(H264Tables.runs, $0 * 15..<$0 * 15 + 15, 5) }
    }
}
struct FilmCodes: Sendable {
    let codes: Codes
    init(_ c: Codes) { codes = c }
    @inline(__always) func next(_ b: inout FilmBits) -> Int {
        let a = b.ahead, w = codes.width
        var e = codes.entries[Int(truncatingIfNeeded: a &>> UInt64(64 &- w))]
        if e & 0x8000_0000 != 0 { e = codes.entries[Int(e &>> 8 & 0x7F_FFFF) &+ Int(truncatingIfNeeded: (a &<< UInt64(w)) &>> UInt64(64 &- Int(e & 255)))] }
        b.position &+= Int(e & 255)
        return e == 0 ? -1 : Int(e &>> 8)
    }
}
