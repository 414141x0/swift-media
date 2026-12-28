// Film/HEVCBlocks.swift
// Reads one part of a picture tree by tree, each of up to 64 by 64 pixels, and makes the pixels.

import MediaBits

/// Where four by four pixels came from, in up to two other pictures.
struct Moved: Equatable {
    /// How far, in quarters of a pixel: across and down for the first list, then for the second.
    var v = SIMD4<Int16>(repeating: 0)
    /// Which one of each list, or -1, and which picture that is.
    var places = SIMD2<Int8>(repeating: -1), pictures = SIMD2<Int8>(repeating: -1)
}
/// The same for 16 by 16 pixels of a picture that is done, for those that come after it.
struct Settled {
    var v = SIMD4<Int16>(repeating: 0), orders = SIMD2<Int32>(repeating: 0)
    /// For each list 0 if it has one, 1 if that is a picture that was kept for long, or -1.
    var kinds = SIMD2<Int8>(repeating: -1)
}

/// The numbers of a picture that can be finer than eight bits: brightness, and both colours.
typealias WidePlanes = InlineArray<3, [UInt16]>

/// A picture that others are made from, as a part of a picture sees it.
struct WideReference { let frame: Frame, order: Int, isLong: Bool, number: Int8 }

/// One part of a picture, and all that is needed to read it.
struct HEVCSlice: Sendable { let data: [UInt8], position: Int, part: HEVCPart, look: HEVCLook, lists: [[WideReference]] }
/// All that is needed to make a picture.
struct HEVCJob: Sendable {
    /// The number is another for each film.
    let film: HEVCFilm, filmNumber: Int, frame: Frame, order: Int, tiles: (columns: [Int], rows: [Int]), parts: [HEVCSlice]
}

/// Makes one picture after the other.
struct HEVCMaker: ~Copyable {
    private var blocks: HEVCBlocks?, filmNumber = -1, job: HEVCJob?, next = 0
    mutating func begin(_ j: HEVCJob) {
        if blocks == nil || filmNumber != j.filmNumber { blocks = HEVCBlocks(j.film); filmNumber = j.filmNumber }
        blocks!.begin(j.frame)
        job = j; next = 0
    }
    mutating func goOn() -> Progress {
        guard let j = job else { return .done }
        while true {
            // What is damaged is left as it is, and the next part tried.
            switch blocks!.goOn() { case .done: break; case let p: return p }
            if next == j.parts.count { break }
            blocks!.begin(j.parts[next], order: j.order, j.tiles)
            next += 1
        }
        blocks!.finish()
        job = nil
        return .more
    }
}

/// How the pixels of a large block are changed at last: by their brightness, or where they are darker or brighter than their neighbours.
struct Softening {
    /// For brightness and both colours: 0 for nothing, 1 by brightness, 2 along an edge. Then which brightness, or which direction.
    var kinds = SIMD4<UInt8>(repeating: 0), places = SIMD4<UInt8>(repeating: 0)
    var offsets = InlineArray<3, SIMD4<Int16>>(repeating: .zero)
}

struct HEVCBlocks: ~Copyable {
    typealias V = SIMD2<Int16>
    typealias Place = HEVCTables.Place
    let film: HEVCFilm, layout: PictureLayout, colorLayout: Int
    /// How many blocks of four by four, and of the largest size, there are in a row and a column.
    let wide4: Int, high4: Int, wide: Int, high: Int
    var planes: WidePlanes

    // For four by four pixels each.
    /// 1 if it is done, 2 if it was guessed from around it, 4 if nothing was said of it, 8 if its pixels must stay as they are, 16 if it has
    /// numbers, and above that, how often its tree was cut.
    var notes: [UInt8]
    var scales: [Int8], moved: [Moved]
    /// Whether an edge is at the left (1) or above (2) of blocks whose numbers are sent, and the same (4, 8) of those that moved.
    var edges: [UInt8]
    private var modes: [UInt8]
    // For each of the largest blocks.
    var partOf: [Int32], tileOf: [Int32], softenings: [Softening]
    private var order: [Int] = [], turnOf: [Int] = [], columns: [Int] = [], rows: [Int] = []
    /// Each part of the picture, for what is smoothed later.
    struct PartLook { var isSharp: Bool, beta: Int, limit: Int, joins: Bool, joinsTiles: Bool, colorOffsets: SIMD2<Int>, orders: InlineArray<32, Int32>, kinds: InlineArray<32, Int8> }
    var looks: [PartLook] = []
    /// Whether any pixels are corrected, and whether any must stay as they are.
    var hasSoftening = false, hasKept = false

    // The picture that is made: how many of the largest blocks in each row are done, how many rows are, are smooth, and corrected, and how many
    // bands are out.
    private var frame: Frame?, rowCounts: [Int], rowsDone = 0, rowsSmooth = 0, rowsCorrected = 0, bandsOut = 0
    /// Rows as they were before they were corrected, with one above and below, for each plane, and which row of blocks that is.
    var uncorrected: WidePlanes = [[], [], []], uncorrectedRow = InlineArray<3, Int>(repeating: -2)

    // The part that is read.
    private var isPartDone = true, turn = 0, isBeginning = true, isFresh = false
    /// Whether the largest block has begun, and how things were then. If it needs something of another picture that isn't there yet, it is read
    /// once more.
    private var isTreeBegun = false, readerThen: Arithmetic<512>, scalesThen = (0, 0, false), missing: (frame: Frame, band: Int)?
    var reader: Arithmetic<512>
    private var part: HEVCPart!, look: HEVCLook!, partNumber: Int32 = -1, lists: [[WideReference]] = [[], []], now = 0
    private var rowStates = InlineArray<512, UInt8>(repeating: 0), endStates = InlineArray<512, UInt8>(repeating: 0)
    /// How many bands of each picture in the lists are known to be there, and the numbers of those that were used already.
    private var known = InlineArray<32, Int>(repeating: 0), pixels: [[UInt16]] = [], motionThen: [Settled] = [], motionBand = -1
    private var earlier: Frame?, isAllBefore = false
    /// What frequencies are multiplied with, by size and kind, if not all with the same.
    private var factors: [[UInt8]] = []
    // The largest block that is read, and what of it is known.
    private var tree = 0, treeX = 0, treeY = 0
    private var scale = 0, usualScale = 0, isScaleRead = false, scaleSize = 0
    private var isExact = false, isGuessed = false, colorMode = 0
    private var waves = Waves(repeating: 0), first = Middle(repeating: .zero), second = Middle(repeating: .zero), around = Around(repeating: 0)
    private var merged = InlineArray<8, Moved>(repeating: Moved())
    /// In which order the numbers of 4 by 4 and of 8 by 8 or 2 by 2 blocks come, along the diagonals, by rows, and by columns.
    private let scan4: InlineArray<64, UInt8>, scan2: InlineArray<64, UInt8>, scan8: InlineArray<64, UInt8>
    private var found = InlineArray<16, UInt8>(repeating: 0), levels = InlineArray<16, Int32>(repeating: 0), groups = InlineArray<128, UInt8>(repeating: 0)

    init(_ f: HEVCFilm) {
        film = f
        wide = f.wide; high = f.high
        wide4 = wide << (f.tree - 2); high4 = high << (f.tree - 2)
        layout = f.layout; colorLayout = layout.colorStride
        planes = [[UInt16](repeating: 0, count: layout.size), [UInt16](repeating: 1 << UInt16(f.colorBits - 1), count: layout.size / 4), [UInt16](repeating: 1 << UInt16(f.colorBits - 1), count: layout.size / 4)]
        let n = wide4 * high4
        notes = [UInt8](repeating: 0, count: n); edges = notes; modes = notes; scales = [Int8](repeating: 0, count: n); moved = [Moved](repeating: Moved(), count: n)
        partOf = [Int32](repeating: -1, count: wide * high); tileOf = partOf; softenings = [Softening](repeating: Softening(), count: wide * high)
        reader = Arithmetic([]); readerThen = Arithmetic([])
        rowCounts = [Int](repeating: 0, count: high)
        func scans(_ n: Int) -> InlineArray<64, UInt8> {
            var all = InlineArray<64, UInt8>(repeating: 0)
            let d = HEVCMatrices.diagonal(n)
            for i in 0..<n * n { all[i] = UInt8(d[i].y << 4 | d[i].x); if n < 5 { all[16 + i] = UInt8((i / n) << 4 | i % n); all[32 + i] = UInt8((i % n) << 4 | i / n) } }
            return all
        }
        scan4 = scans(4); scan2 = scans(2); scan8 = scans(8)
    }
    // MARK: - A picture

    /// Begins a picture.
    mutating func begin(_ f: Frame) {
        frame = f
        for i in notes.indices { notes[i] = 0 }
        for i in edges.indices { edges[i] = 0 }
        for i in partOf.indices { partOf[i] = -1; softenings[i] = Softening() }
        for i in rowCounts.indices { rowCounts[i] = 0 }
        looks.removeAll(keepingCapacity: true); hasSoftening = false; hasKept = false; partNumber = -1
        rowsDone = 0; rowsSmooth = 0; rowsCorrected = 0; bandsOut = 0; isPartDone = true; missing = nil
        uncorrectedRow = InlineArray(repeating: -2)
    }
    /// One of the largest blocks is complete. Returns whether another band is.
    private mutating func settle() -> Bool {
        if isFresh { rowCounts[treeY] += 1 }
        while rowsDone < high, rowCounts[rowsDone] == wide { rowsDone += 1 }
        return smooth(rowsDone == high ? high : rowsDone - 1)
    }
    /// Smooths and corrects rows of blocks, as far as those below them are there, and shows them.
    private mutating func smooth(_ rows: Int) -> Bool {
        guard rowsSmooth < rows else { return false }
        while rowsSmooth < rows { smoothRow(rowsSmooth); rowsSmooth += 1 }
        // The last pixels of a row are smoothed with the next one.
        let count = rowsSmooth == high ? high : rowsSmooth - 1
        while rowsCorrected < count { if hasSoftening { correctRow(rowsCorrected) }; rowsCorrected += 1 }
        return show(rowsSmooth == high ? layout.height : film.hasSoft ? rowsCorrected << film.tree : rowsSmooth << film.tree - 4)
    }
    /// Shows what is left. What is missing is black.
    mutating func finish() {
        if rowsDone < high {
            for t in 0..<wide * high where partOf[t] < 0 {
                let n = 1 << film.tree, x = t % wide * n, y = t / wide * n
                for c in 0..<3 {
                    let half = c > 0 ? 1 : 0, stride = c > 0 ? colorLayout : layout.stride, start = c > 0 ? layout.colorStart : layout.start, v: UInt16 = c > 0 ? 1 << UInt16(film.colorBits - 1) : 0
                    for j in y >> half..<min(y + n, layout.height) >> half { for i in x >> half..<min(x + n, layout.width) >> half { planes[c][start + j * stride + i] = v } }
                }
            }
        }
        _ = smooth(high)
        frame = nil
    }
    /// Gives away the bands that are complete with the first rows of pixels.
    private mutating func show(_ rows: Int) -> Bool {
        let before = bandsOut
        while bandsOut < layout.count, rows >= min((bandsOut + 1) * layout.high, layout.height) {
            var all: [UInt16] = []
            all.reserveCapacity(layout.size(bandsOut))
            for c in 0..<3 { layout.add(bandsOut, &planes[c], isColor: c > 0, to: &all) }
            // Several pixels are always read at once, even where fewer are left.
            for _ in 0..<16 { all.append(0) }
            frame!.add(Band(wide: all, settled: settled(bandsOut)))
            bandsOut += 1
        }
        return bandsOut > before
    }
    /// Where the blocks of a band came from, for later pictures.
    private mutating func settled(_ band: Int) -> [Settled] {
        guard film.hasMotion else { return [] }
        let w = (film.width + 15) / 16, first = band * layout.high / 16, end = min(first + layout.high / 16, (film.height + 15) / 16)
        var all = [Settled](repeating: Settled(), count: w * (end - first))
        for y in first..<end {
            for x in 0..<w {
                let m = moved[y * 4 * wide4 + x * 4], k = partOf[((y * 16) >> film.tree) * wide + (x * 16) >> film.tree]
                guard k >= 0, notes[y * 4 * wide4 + x * 4] & 3 == 1 else { continue }
                var s = Settled(v: m.v)
                for l in 0..<2 where m.places[l] >= 0 { let i = l * 16 + Int(m.places[l]) & 15; s.orders[l] = looks[Int(k)].orders[i]; s.kinds[l] = looks[Int(k)].kinds[i] }
                all[(y - first) * w + x] = s
            }
        }
        return all
    }

    // MARK: - A part of a picture

    /// Begins a part.
    mutating func begin(_ s: HEVCSlice, order now: Int, _ tiles: (columns: [Int], rows: [Int])) {
        let p = s.part, l = s.look, lists = s.lists
        part = p; look = l; self.now = now
        isPartDone = true
        if p.isFirst || order.isEmpty || columns != tiles.columns || rows != tiles.rows { setTiles(tiles) }
        if !p.isContinued {
            // Without any pictures to be made from, there is nothing to begin with.
            guard p.kind == .whole || lists[0].count == p.counts[0] && lists[1].count == p.counts[1] else { return }
            self.lists = lists
            partNumber += 1
            var s = PartLook(isSharp: p.isSharp, beta: p.beta, limit: p.limit, joins: p.joins, joinsTiles: l.joinsTiles, colorOffsets: l.colorOffsets, orders: InlineArray(repeating: 0), kinds: InlineArray(repeating: -1))
            hasKept = hasKept || l.canBypass || film.isPlainKept
            for k in 0..<2 { for (i, r) in lists[k].enumerated().prefix(16) { s.orders[k * 16 + i] = Int32(r.order); s.kinds[k * 16 + i] = r.isLong ? 1 : 0 } }
            looks.append(s)
            isAllBefore = lists.allSatisfy { $0.allSatisfy { $0.order <= now } }
            for i in 0..<32 { known[i] = 0 }
            pixels.removeAll(keepingCapacity: true)
            for _ in 0..<(16 + lists[1].count) * layout.count { pixels.append([]) }
            motionBand = -1
            earlier = p.hasMotion && p.kind != .whole ? lists[p.isMotionFromFirst ? 0 : 1][p.motionPlace].frame : nil
            factors = []
            if film.hasMatrices, let m = l.matrices ?? film.matrices {
                for size in 2..<6 { for kind in 0..<6 { let n = 1 << size; factors.append((0..<n * n).map { UInt8(m.factor(size, size == 5 ? kind / 3 * 3 : kind, $0 % n, $0 / n)) }) } }
            }
        }
        guard partNumber >= 0, p.start < order.count else { return }
        scaleSize = film.tree - (l.hasScales ? l.scaleDepth : 0)
        reader = Arithmetic(s.data)
        reader.start(at: s.position / 8)
        turn = turnOf[p.start]; isBeginning = true; isTreeBegun = false; isPartDone = false
    }
    /// Goes on until the part ends, another band is done, or something of another picture is missing.
    mutating func goOn() -> Progress {
        while !isPartDone {
            if !isTreeBegun { beginTree() }
            // How things had moved in another picture has to be known.
            if let e = earlier { let k = e.layout.band((treeY + 1) << film.tree - 1); if e.count <= k { return .waits(e, k) } }
            readSoftening(part)
            guard cut(treeX << film.tree, treeY << film.tree, film.tree, 0) else {
                forgetTree()
                if let m = missing {
                    missing = nil
                    reader = readerThen; (scale, usualScale, isScaleRead) = scalesThen
                    return .waits(m.frame, m.band)
                }
                if isFresh { partOf[tree] = -1 }
                isPartDone = true
                break
            }
            isTreeBegun = false
            let isMore = settle()
            isPartDone = !advance()
            if isMore { return .more }
        }
        return .done
    }
    /// Goes to the next one of the largest blocks. Returns false if there is none in this part.
    private mutating func advance() -> Bool {
        let isEnd = reader.isEnd()
        if look.isRowByRow, treeX > 0, columns.contains(treeX - 1) { rowStates = reader.states }
        turn += 1
        if isEnd { if look.canContinue { endStates = reader.states }; return false }
        guard turn < order.count, !reader.isShort else { return false }
        if tileOf[order[turn]] != tileOf[tree] || look.isRowByRow && columns.contains(order[turn] % wide) {
            guard reader.isEnd() else { return false }
            reader.start(at: reader.byte)
        }
        return true
    }
    private mutating func beginTree() {
        tree = order[turn]; treeX = tree % wide; treeY = tree / wide
        let isTile = turn == 0 || tileOf[order[turn - 1]] != tileOf[tree], isRow = look.isRowByRow && columns.contains(treeX)
        isFresh = partOf[tree] < 0
        // It comes again, which only happens in damaged films. Nothing of it is known any more.
        if !isFresh { forgetTree() }
        partOf[tree] = partNumber
        if isTile { begin(part, look) } else if isRow {
            // What was learned after the second block of the row above, if that is there.
            let above = tree - wide + 1
            if treeY > 0, treeX + 1 < wide, partOf[above] == partNumber, tileOf[above] == tileOf[tree] { reader.states = rowStates } else { begin(part, look) }
        } else if isBeginning { if part.isContinued { reader.states = endStates } else { begin(part, look) } }
        if isTile || isRow || isBeginning && !part.isContinued { scale = part.scale }
        isBeginning = false; isTreeBegun = true
        readerThen = reader; scalesThen = (scale, usualScale, isScaleRead)
    }
    private mutating func forgetTree() {
        let n = 1 << (film.tree - 2), from = treeY * n * wide4 + treeX * n
        for y in 0..<n { for x in 0..<n { notes[from + y * wide4 + x] = 0; edges[from + y * wide4 + x] = 0 } }
    }
    private mutating func setTiles(_ t: (columns: [Int], rows: [Int])) {
        columns = t.columns; rows = t.rows
        order = []; turnOf = [Int](repeating: 0, count: wide * high)
        var number: Int32 = 0
        for j in 1..<rows.count { for i in 1..<columns.count {
            for y in rows[j - 1]..<rows[j] { for x in columns[i - 1]..<columns[i] { turnOf[y * wide + x] = order.count; tileOf[y * wide + x] = number; order.append(y * wide + x) } }
            number += 1
        } }
    }
    private mutating func begin(_ p: HEVCPart, _ l: HEVCLook) {
        let kind = p.kind == .whole ? 0 : (p.kind == .one) != p.isOtherStart ? 1 : 2, all = HEVCTables.contexts[kind]
        for i in 0..<Place.count {
            let v = Int(all[i]), s = min(max((((v >> 4) * 5 - 45) * min(max(p.scale, 0), 51)) >> 4 + (v & 15) << 3 - 16, 1), 126)
            reader.states[i] = UInt8(s < 64 ? (63 - s) << 1 : (s - 64) << 1 | 1)
        }
    }
    @inline(__always) private mutating func flag(_ i: Int) -> Bool { reader.bit(i) == 1 }

    private mutating func readSoftening(_ p: HEVCPart) {
        guard p.hasSoftBright || p.hasSoftColor else { return }
        hasSoftening = true
        if treeX > 0, partOf[tree - 1] == partNumber, tileOf[tree - 1] == tileOf[tree], flag(Place.softMerge) { softenings[tree] = softenings[tree - 1]; return }
        if treeY > 0, partOf[tree - wide] == partNumber, tileOf[tree - wide] == tileOf[tree], flag(Place.softMerge) { softenings[tree] = softenings[tree - wide]; return }
        var s = Softening()
        for c in 0..<(film.colorKind > 0 ? 3 : 1) where c == 0 ? p.hasSoftBright : p.hasSoftColor {
            if c == 2 { s.kinds[2] = s.kinds[1] } else { s.kinds[c] = flag(Place.softKind) ? UInt8(1 + reader.even()) : 0 }
            if s.kinds[c] == 0 { continue }
            let bits = c == 0 ? film.bits : film.colorBits, most = 1 << (min(bits, 10) - 5) - 1
            var o = SIMD4<Int16>.zero
            for i in 0..<4 { var v = 0; while v < most, reader.even() == 1 { v += 1 }; o[i] = Int16(v) }
            if s.kinds[c] == 1 {
                for i in 0..<4 where o[i] != 0 { if reader.even() == 1 { o[i] = -o[i] } }
                s.places[c] = UInt8(reader.even(5))
            } else {
                o[2] = -o[2]; o[3] = -o[3]
                s.places[c] = c == 2 ? s.places[1] : UInt8(reader.even(2))
            }
            s.offsets[c] = o
        }
        softenings[tree] = s
    }

    // MARK: - Trees

    @inline(__always) private func at4(_ x: Int, _ y: Int) -> Int { (y &>> 2) &* wide4 &+ x &>> 2 }
    /// Whether something is there that comes before what is read now, in the same part and tile.
    @inline(__always) private mutating func isThere(_ x: Int, _ y: Int) -> Bool {
        if x < 0 || y < 0 || x >= film.width || y >= film.height || notes[at4(x, y)] & 1 == 0 { return false }
        let t = (y &>> film.tree) &* wide &+ x &>> film.tree
        return t == tree || partOf[t] == partNumber && tileOf[t] == tileOf[tree]
    }

    private mutating func cut(_ x: Int, _ y: Int, _ log: Int, _ depth: Int) -> Bool {
        let n = 1 << log
        var isCut = log > film.block
        if isCut, x + n <= film.width, y + n <= film.height {
            let c = (isThere(x - 1, y) && Int(notes[at4(x - 1, y)] >> 5) > depth ? 1 : 0) + (isThere(x, y - 1) && Int(notes[at4(x, y - 1)] >> 5) > depth ? 1 : 0)
            isCut = flag(Place.split + c)
        }
        if log == scaleSize || log > scaleSize && !isCut { isScaleRead = false; expectScale(x, y) }
        if !isCut { return block(x, y, log, depth) }
        let h = n / 2
        for k in 0..<4 { let a = x + (k & 1) * h, b = y + (k >> 1) * h; if a < film.width, b < film.height, !cut(a, b, log - 1, depth + 1) { return false } }
        return true
    }
    /// How coarse numbers are is expected to be like around a block, and like before it.
    private mutating func expectScale(_ x: Int, _ y: Int) {
        let mask = 1 << film.tree - 1
        let a = x & mask > 0 && isThere(x - 1, y) ? Int(scales[at4(x - 1, y)]) : scale, b = y & mask > 0 && isThere(x, y - 1) ? Int(scales[at4(x, y - 1)]) : scale
        usualScale = (a + b + 1) >> 1
        scale = usualScale
    }

    private mutating func block(_ x: Int, _ y: Int, _ log: Int, _ depth: Int) -> Bool {
        let n = 1 << log, q = n / 4, from = at4(x, y), isWhole = part.kind == .whole
        isExact = look.canBypass && flag(Place.bypass)
        var note = UInt8(depth << 5) | (isExact ? 8 : 0), isSkipped = false
        if !isWhole {
            let c = (isThere(x - 1, y) && notes[at4(x - 1, y)] & 4 != 0 ? 1 : 0) + (isThere(x, y - 1) && notes[at4(x, y - 1)] & 4 != 0 ? 1 : 0)
            isSkipped = flag(Place.skip + c)
        }
        isGuessed = !isSkipped && (isWhole || flag(Place.mode))
        note |= (isGuessed ? 2 : 0) | (isSkipped ? 4 : 0)
        for j in 0..<q { for i in 0..<q { notes[from + j * wide4 + i] = note } }
        markEdges(x, y, n, 1)
        if isSkipped {
            guard piece(x, y, n, n, x, y, n, 0, 0, isSkipped: true) != nil else { return false }
            finish(from, q)
            return true
        }
        // 0 is one piece, 1 two above each other, 2 two next to each other, 3 four, and then two that aren't equal.
        var shape = 0
        if !isGuessed || log == film.block { shape = readShape(log) }
        var hasRest = true, depthLeft = 0
        if isGuessed {
            if shape == 0, film.hasPlain, film.plainLog...film.largePlain ~= log, reader.isEnd() {
                guard readPlain(x, y, n) else { return false }
                for j in 0..<q { for i in 0..<q { modes[from + j * wide4 + i] = 1; notes[from + j * wide4 + i] = note | 1 | (film.isPlainKept ? 8 : 0) } }
                finish(from, q)
                return true
            }
            readModes(x, y, n, isCut: shape == 3)
            depthLeft = film.guessedDepth + (shape == 3 ? 1 : 0)
        } else {
            let h = n / 2, e = n / 4
            let pieces: [(Int, Int, Int, Int)] = switch shape {
            case 0: [(0, 0, n, n)]
            case 1: [(0, 0, n, h), (0, h, n, h)]
            case 2: [(0, 0, h, n), (h, 0, h, n)]
            case 3: [(0, 0, h, h), (h, 0, h, h), (0, h, h, h), (h, h, h, h)]
            case 4: [(0, 0, n, e), (0, e, n, n - e)]
            case 5: [(0, 0, n, n - e), (0, n - e, n, e)]
            case 6: [(0, 0, e, n), (e, 0, n - e, n)]
            default: [(0, 0, n - e, n), (n - e, 0, e, n)]
            }
            var isMerged = false
            for (i, p) in pieces.enumerated() {
                guard let m = piece(x + p.0, y + p.1, p.2, p.3, x, y, n, i, shape) else { return false }
                isMerged = m
                if i > 0 { markEdges(x + p.0, y + p.1, p.2, p.3, 4) }
            }
            if !(shape == 0 && isMerged) { hasRest = flag(Place.hasRest) }
            depthLeft = film.movedDepth
        }
        if hasRest {
            let mustCut = isGuessed ? shape == 3 : film.movedDepth == 0 && shape != 0
            guard rest(x, y, x, y, log, 0, 0, depthLeft, mustCut, true, true) else { return false }
        } else if isGuessed { return false }
        finish(from, q)
        return true
    }
    private mutating func finish(_ from: Int, _ q: Int) { for j in 0..<q { for i in 0..<q { scales[from + j * wide4 + i] = Int8(truncatingIfNeeded: scale) } } }
    private mutating func markDone(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ more: UInt8 = 0) {
        let from = at4(x, y)
        for j in 0..<h / 4 { for i in 0..<w / 4 { notes[from + j * wide4 + i] |= 1 | more } }
    }
    @inline(__always) private mutating func markEdges(_ x: Int, _ y: Int, _ n: Int, _ kind: UInt8) { markEdges(x, y, n, n, kind) }
    private mutating func markEdges(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ kind: UInt8) {
        let from = at4(x, y)
        if x & 7 == 0 { for j in 0..<h / 4 { edges[from + j * wide4] |= kind } }
        if y & 7 == 0 { for i in 0..<w / 4 { edges[from + i] |= kind << 1 } }
    }
    private mutating func readShape(_ log: Int) -> Int {
        if flag(Place.cut) { return 0 }
        if isGuessed { return 3 }
        if log == film.block {
            if flag(Place.cut + 1) { return 1 }
            return log == 3 || flag(Place.cut + 2) ? 2 : 3
        }
        let isFlat = flag(Place.cut + 1)
        if !film.hasOdd || flag(Place.cut + 3) { return isFlat ? 1 : 2 }
        return (isFlat ? 4 : 6) + reader.even()
    }
    private mutating func readPlain(_ x: Int, _ y: Int, _ n: Int) -> Bool {
        var b = FilmBits(reader.data, at: reader.byte * 8)
        for c in 0..<(film.colorKind > 0 ? 3 : 1) {
            let s = c == 0 ? n : n / 2, bits = c == 0 ? film.plainBits : film.plainColorBits, up = UInt16((c == 0 ? film.bits : film.colorBits) - bits)
            let stride = c == 0 ? layout.stride : colorLayout, at = c == 0 ? layout.start + y * stride + x : layout.colorStart + y / 2 * stride + x / 2
            for j in 0..<s { for i in 0..<s { planes[c][at + j * stride + i] = UInt16(b.take(bits)) << up } }
        }
        reader.start(at: (b.position + 7) / 8)
        return !b.isShort
    }
    /// In which directions the pixels of a block are guessed: expected to be like at the left and above.
    private mutating func readModes(_ x: Int, _ y: Int, _ n: Int, isCut: Bool) {
        let count = isCut ? 4 : 1, s = isCut ? n / 2 : n
        var isUsual = SIMD4<UInt8>(repeating: 0)
        for k in 0..<count { isUsual[k] = UInt8(reader.bit(Place.usual)) }
        for k in 0..<count {
            let px = x + (k & 1) * s, py = y + (k >> 1) * s
            // Within this block nothing is marked as done yet.
            let hasLeft = k & 1 == 1 || isThere(px - 1, py) && notes[at4(px - 1, py)] & 2 != 0, hasTop = k > 1 || py & (1 << film.tree - 1) > 0 && isThere(px, py - 1) && notes[at4(px, py - 1)] & 2 != 0
            let a = hasLeft ? Int(modes[at4(px - 1, py)]) : 1, b = hasTop ? Int(modes[at4(px, py - 1)]) : 1
            var c = (a, b, 0)
            if a == b { c = a < 2 ? (0, 1, 26) : (a, 2 + (a + 29) % 32, 2 + (a - 1) % 32) } else { c.2 = a != 0 && b != 0 ? 0 : a != 1 && b != 1 ? 1 : 26 }
            var mode = 0
            if isUsual[k] == 1 { mode = reader.even() == 0 ? c.0 : reader.even() == 0 ? c.1 : c.2 } else {
                mode = reader.even(5)
                if c.0 > c.1 { swap(&c.0, &c.1) }
                if c.0 > c.2 { swap(&c.0, &c.2) }
                if c.1 > c.2 { swap(&c.1, &c.2) }
                if mode >= c.0 { mode += 1 }
                if mode >= c.1 { mode += 1 }
                if mode >= c.2 { mode += 1 }
            }
            let from = at4(px, py)
            for j in 0..<s / 4 { for i in 0..<s / 4 { modes[from + j * wide4 + i] = UInt8(mode) } }
        }
        guard film.colorKind > 0 else { return }
        let mode = Int(modes[at4(x, y)])
        if !flag(Place.colorMode) { colorMode = mode } else { let k = [0, 26, 10, 1][reader.even(2)]; colorMode = k == mode ? 34 : k }
    }

    // MARK: - What is added

    /// Reads the numbers of a block, which can be cut again, and makes its pixels.
    /// - Parameters:
    ///   - bx: Where the block began that this one is a quarter of.
    ///   - quarter: Which one it is.
    ///   - hasBlue: Whether there can be numbers for the colours.
    private mutating func rest(_ x: Int, _ y: Int, _ bx: Int, _ by: Int, _ log: Int, _ depth: Int, _ quarter: Int, _ depthLeft: Int, _ mustCut: Bool, _ hasBlue: Bool, _ hasRed: Bool) -> Bool {
        let isCut = log <= film.wave && log > film.smallWave && depth < depthLeft && !(mustCut && isGuessed && depth == 0) ? flag(Place.splitRest + 5 - log) : log > film.wave || mustCut && depth == 0
        var blue = hasBlue, red = hasRed
        if film.colorKind == 0 { blue = false; red = false }
        else if log > 2 { blue = blue && flag(Place.hasColor + depth); red = red && flag(Place.hasColor + depth) }
        else if depth == 0 { blue = false; red = false }
        if isCut {
            guard log > 2 else { return false }
            let h = 1 << (log - 1)
            for k in 0..<4 { guard rest(x + (k & 1) * h, y + (k >> 1) * h, x, y, log - 1, depth + 1, k, depthLeft, mustCut, blue, red) else { return false } }
            return true
        }
        let n = 1 << log, bright = isGuessed || depth > 0 || blue || red ? flag(Place.hasBright + (depth == 0 ? 1 : 0)) : true
        markEdges(x, y, n, 1)
        if bright || blue || red, look.hasScales, !isScaleRead { guard readScale() else { return false } }
        let mode = Int(modes[at4(x, y)])
        if isGuessed { guess(0, x, y, log, mode) }
        if bright { numbers(0, x, y, log, isGuessed ? mode : -1) }
        markDone(x, y, n, n, bright ? 16 : 0)
        guard film.colorKind > 0, log > 2 || quarter == 3 else { return !reader.isShort }
        // The colours of four small blocks are one.
        let cx = log > 2 ? x : bx, cy = log > 2 ? y : by, size = max(log - 1, 2)
        for c in 1..<3 {
            if isGuessed { guess(c, cx, cy, size, colorMode) }
            if c == 1 ? blue : red { numbers(c, cx, cy, size, isGuessed ? colorMode : -1) }
        }
        return !reader.isShort
    }
    private mutating func readScale() -> Bool {
        isScaleRead = true
        var d = 0
        if flag(Place.scale) { d = 1; while d < 5, flag(Place.scale + 1) { d += 1 } }
        if d == 5 {
            var k = 0
            while k < 16, reader.even() == 1 { d += 1 << k; k += 1 }
            d += reader.even(k)
        }
        if d > 0, reader.even() == 1 { d = -d }
        let more = 6 * (film.bits - 8)
        guard abs(d) <= 26 + more / 2 else { return false }
        scale = (usualScale + d + 52 + 2 * more) % (52 + more) - more
        return true
    }
    /// How coarse the numbers of a colour are.
    static func colorScale(_ s: Int) -> Int { s < 30 ? s : s >= 43 ? s - 6 : [29, 30, 31, 32, 33, 33, 34, 34, 35, 35, 36, 36, 37][s - 30] }

    /// Reads numbers and adds what they make to the pixels.
    /// - Parameter mode: In which direction the pixels were guessed, or -1.
    private mutating func numbers(_ c: Int, _ x: Int, _ y: Int, _ log: Int, _ mode: Int) {
        let bits = c == 0 ? film.bits : film.colorBits, stride = c == 0 ? layout.stride : colorLayout
        let at = c == 0 ? layout.start &+ y &* stride &+ x : layout.colorStart &+ y / 2 &* stride &+ x / 2
        var q = scale &+ 6 &* (bits &- 8)
        if c > 0 { let more = 6 * (bits - 8), s = min(max(scale + look.colorOffsets[c - 1] + part.colorOffsets[c - 1], -more), 57); q = Self.colorScale(s) + more }
        let isDirect = look.canBeDirect && !isExact && log == 2 && flag(Place.direct + (c > 0 ? 1 : 0))
        let kind = mode < 0 || !(log == 2 || log == 3 && c == 0) ? 0 : 6...14 ~= mode ? 2 : 22...30 ~= mode ? 1 : 0
        let last = readNumbers(c, log, kind, q, bits, hidesSigns: look.hidesSigns && !isExact, isDirect: isDirect)
        if isExact || isDirect { WideBlocks.addPlain(&waves, log, isExact: isExact, bits, &planes[c], at, stride) }
        else { WideBlocks.add(&waves, log, last.x, last.y, isSine: mode >= 0 && c == 0 && log == 2, bits, &planes[c], at, stride) }
    }
    /// Returns the last column and row that has numbers.
    private mutating func readNumbers(_ c: Int, _ log: Int, _ kind: Int, _ q: Int, _ bits: Int, hidesSigns: Bool, isDirect: Bool) -> (x: Int, y: Int) {
        let data = reader.data, d = data.span.bytes
        var r = reader.place
        // Where the last number is.
        let from = c == 0 ? 3 * (log - 2) + (log - 1) >> 2 : 15, shift = c == 0 ? (log + 1) >> 2 : log - 2, most = log << 1 - 1
        var lx = 0, ly = 0
        while lx < most, reader.bit(Place.lastX &+ from &+ lx &>> shift, &r, d) == 1 { lx &+= 1 }
        while ly < most, reader.bit(Place.lastY &+ from &+ ly &>> shift, &r, d) == 1 { ly &+= 1 }
        if lx > 3 { let n = lx >> 1 - 1; lx = (2 + lx & 1) << n + Arithmetic<512>.even(n, &r, d) }
        if ly > 3 { let n = ly >> 1 - 1; ly = (2 + ly & 1) << n + Arithmetic<512>.even(n, &r, d) }
        if kind == 2 { swap(&lx, &ly) }
        // How large a number of 1 is.
        let step = Int32([40, 45, 51, 57, 64, 72][q % 6] << (q / 6)), down = Int32(bits + log - 5), half = Int32(1) << (down - 1)
        let hasFactors = !factors.isEmpty && !(isDirect && log > 2), factor = hasFactors ? factors[(log - 2) * 6 + (isGuessed ? 0 : 3) + c] : []
        let isExact = isExact
        for i in 0..<128 { groups[i] = 0 }
        var g = 0, n = 0
        let gx = lx >> 2, gy = ly >> 2, target = UInt8(gy << 4 | gx), inner = UInt8((ly & 3) << 4 | lx & 3)
        @inline(__always) func group(_ i: Int) -> UInt8 { log == 5 ? scan8[i & 63] : log == 4 ? scan4[i & 15] : log == 3 ? scan2[(kind &* 16 &+ i) & 63] : 0 }
        while g < 63, group(g) != target { g += 1 }
        while n < 15, scan4[(kind &* 16 &+ n) & 63] != inner { n += 1 }
        let lastGroup = g
        var hadMore = false, maxX = 0, maxY = 0
        while g >= 0 {
            let p = group(g), sx = Int(p & 15), sy = Int(p >> 4), here = (sy &* 9 &+ sx) & 127
            let near = Int(groups[(here &+ 1) & 127]) | Int(groups[(here &+ 9) & 127]) &<< 1
            var isOn = true, isExpected = false, count = 0, k = 15
            if g == lastGroup { found[0] = UInt8(n); count = 1; k = n &- 1 }
            else if g > 0 { isOn = reader.bit(Place.group &+ (near != 0 ? 1 : 0) &+ (c > 0 ? 2 : 0), &r, d) == 1; isExpected = true }
            if isOn {
                groups[here] = 1
                let base = Place.found &+ (c > 0 ? 27 : 0) &+ (log == 2 ? 0 : log == 3 ? (kind == 0 || c > 0 ? 9 : 15) : c == 0 ? 21 : 12) &+ (c == 0 && g > 0 && log > 2 ? 3 : 0)
                while k > 0 {
                    let s = scan4[(kind &* 16 &+ k) & 63], a = Int(s & 15), b = Int(s >> 4)
                    var i = 0
                    if log == 2 { i = [0, 1, 4, 5, 2, 3, 4, 5, 6, 6, 8, 8, 7, 7, 8, 8][b &* 4 &+ a] }
                    else { switch near { case 0: i = a &+ b == 0 ? 2 : a &+ b < 3 ? 1 : 0; case 1: i = b == 0 ? 2 : b == 1 ? 1 : 0; case 2: i = a == 0 ? 2 : a == 1 ? 1 : 0; default: i = 2 } }
                    if reader.bit(base &+ i, &r, d) == 1 { found[count & 15] = UInt8(k); count &+= 1; isExpected = false }
                    k &-= 1
                }
                if k == 0 {
                    if isExpected { found[count & 15] = 0; count &+= 1 }
                    else {
                        // The first of all has one of its own.
                        let i = g == 0 ? Place.found &+ (c > 0 ? 27 : 0) : base &+ 2
                        if reader.bit(i, &r, d) == 1 { found[count & 15] = 0; count &+= 1 }
                    }
                }
            }
            if count > 0 {
                // Which are larger than 1, and the first of those than 2.
                let set = (g == 0 || c > 0 ? 0 : 2) &+ (hadMore ? 1 : 0), one = Place.one &+ (c > 0 ? 16 : 0) &+ set &* 4
                var i = 1, large = -1
                for m in 0..<min(count, 8) {
                    let isMore = reader.bit(one &+ i, &r, d)
                    levels[m] = Int32(1 &+ isMore)
                    if isMore == 1 { if large < 0 { large = m }; i = 0 } else if i > 0, i < 3 { i &+= 1 }
                }
                for m in min(count, 8)..<max(count, 8) { levels[m & 15] = 1 }
                hadMore = i == 0
                if large >= 0, reader.bit(Place.two &+ (c > 0 ? 4 : 0) &+ set, &r, d) == 1 { levels[large & 15] = 3 }
                let isHidden = hidesSigns && Int(found[0]) &- Int(found[(count &- 1) & 15]) > 3, signs = count &- (isHidden ? 1 : 0)
                let sign = Arithmetic<512>.even(signs, &r, d) &<< (16 &- signs)
                var rice = 0, sum: Int32 = 0
                for m in 0..<count {
                    var v = levels[m & 15]
                    if v == (m < 8 ? m == large ? 3 : 2 : 1) {
                        var t = 0
                        while t < 32, Arithmetic<512>.even(&r, d) == 1 { t &+= 1 }
                        v &+= Int32(truncatingIfNeeded: t < 4 ? t &<< rice &+ Arithmetic<512>.even(rice, &r, d) : ((1 &<< (t &- 3)) &+ 3 &- 1) &<< rice &+ (t &- 3 &+ rice > 16 ? 0 : Arithmetic<512>.even(t &- 3 &+ rice, &r, d)))
                        if v > 3 &<< Int32(rice), rice < 4 { rice &+= 1 }
                    }
                    sum &+= v
                    if m == count &- 1, isHidden { if sum & 1 == 1 { v = 0 &- v } } else if sign &>> (15 &- m) & 1 == 1 { v = 0 &- v }
                    let s = scan4[(kind &* 16 &+ Int(found[m & 15])) & 63], px = sx &* 4 &+ Int(s & 15), py = sy &* 4 &+ Int(s >> 4)
                    maxX = max(maxX, px); maxY = max(maxY, py)
                    if !isExact {
                        let f = hasFactors ? Int64(factor[py &<< log &+ px]) : 16
                        v = Int32(truncatingIfNeeded: min(max((Int64(v) &* Int64(step) &* f &+ Int64(half)) &>> Int64(down), -32768), 32767))
                    }
                    waves[(py &* 32 &+ px) & 1023] = Int16(truncatingIfNeeded: v)
                }
            }
            g &-= 1
        }
        reader.place = r
        return (maxX, maxY)
    }

    /// Guesses the pixels of a block from those around it.
    private mutating func guess(_ c: Int, _ x: Int, _ y: Int, _ log: Int, _ mode: Int) {
        let n = 1 << log, stride = c == 0 ? layout.stride : colorLayout, bits = c == 0 ? film.bits : film.colorBits
        let at = c == 0 ? layout.start &+ y &* stride &+ x : layout.colorStart &+ y / 2 &* stride &+ x / 2, unit = c == 0 ? 4 : 2, count = 2 * n / unit
        let isAlone = look.isIntraAlone, middle = 128
        @inline(__always) func has(_ x: Int, _ y: Int) -> Bool { isThere(x, y) && (!isAlone || notes[at4(x, y)] & 2 != 0) }
        // From below at the left to the corner and on to the right. What isn't there is like what comes before it.
        var last: UInt16 = 0, missing = 0, hasAny = false
        for i in (0..<count).reversed() {
            let from = middle &- 1 &- i &* unit
            if has(x &- 1, y &+ i &* 4) {
                for k in (0..<unit).reversed() { around[(from &- k) & 255] = planes[c][at &+ (i &* unit &+ k) &* stride &- 1] }
                if !hasAny { hasAny = true; let v = around[(from &- unit &+ 1) & 255]; for k in 0..<missing { around[(middle &- 2 &* n &+ k) & 255] = v } }
                last = around[from & 255]
            } else if hasAny { for k in 0..<unit { around[(from &- k) & 255] = last } } else { missing &+= unit }
        }
        if has(x &- 1, y &- 1) {
            last = planes[c][at &- stride &- 1]; around[middle] = last
            if !hasAny { hasAny = true; for k in 0..<missing { around[(middle &- 2 &* n &+ k) & 255] = last } }
        } else if hasAny { around[middle] = last } else { missing &+= 1 }
        for i in 0..<count {
            let from = middle &+ 1 &+ i &* unit
            if has(x &+ i &* 4, y &- 1) {
                for k in 0..<unit { around[(from &+ k) & 255] = planes[c][at &- stride &+ i &* unit &+ k] }
                if !hasAny { hasAny = true; let v = around[from & 255]; for k in 0..<missing { around[(middle &- 2 &* n &+ k) & 255] = v } }
                last = around[(from &+ unit &- 1) & 255]
            } else if hasAny { for k in 0..<unit { around[(from &+ k) & 255] = last } } else { missing &+= unit }
        }
        if !hasAny { for k in 0...4 * n { around[(middle &- 2 &* n &+ k) & 255] = 1 << UInt16(bits - 1) } }
        if c == 0 { WideBlocks.soften(&around, n, mode, isStrong: film.isStrong, bits) }
        WideBlocks.guess(&around, n, mode, isColor: c > 0, bits, &planes[c], at, stride)
    }

    // MARK: - Motion

    /// Reads where a piece of a block came from, and brings it. Returns whether it is like another piece, or nothing if it is damaged.
    private mutating func piece(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ bx: Int, _ by: Int, _ n: Int, _ index: Int, _ shape: Int, isSkipped: Bool = false) -> Bool? {
        var m = Moved()
        let isMerged = isSkipped || flag(Place.merge), isTwo = part.kind == .two
        if isMerged {
            var k = 0
            if part.merges > 1, flag(Place.mergePlace) { k = 1; while k < part.merges - 1, reader.even() == 1 { k += 1 } }
            // Small blocks can all be like the same ones, so that they don't have to wait for each other.
            if look.mergeLog > 2, n == 8 { merge(bx, by, n, n, 0, 0, k) } else { merge(x, y, w, h, index, shape, k) }
            m = merged[k & 7]
            if m.places[0] >= 0, m.places[1] >= 0, w + h == 12 { m.places[1] = -1; m.v.highHalf = .zero }
        } else {
            var use = 1
            if isTwo {
                if w + h != 12, flag(Place.lists + Int(notes[at4(bx, by)] >> 5)) { use = 3 } else { use = flag(Place.lists + 4) ? 2 : 1 }
            }
            for l in 0..<2 where use >> l & 1 == 1 {
                let count = part.counts[l]
                var p = 0
                while p < count - 1, p < 2 ? flag(Place.place + p) : reader.even() == 1 { p += 1 }
                let d = l == 1 && part.hasNoSecondChange && use == 3 ? V.zero : readChange()
                let isOther = flag(Place.guess), g = expect(x, y, w, h, l, p, isOther)
                m.places[l] = Int8(p)
                let v = g &+ d
                m.v[l * 2] = v.x; m.v[l * 2 + 1] = v.y
            }
        }
        for l in 0..<2 {
            if m.places[l] < 0 { m.pictures[l] = -1; continue }
            guard Int(m.places[l]) < lists[l].count else { return nil }
            m.pictures[l] = lists[l][Int(m.places[l])].number
        }
        for l in 0..<2 where m.places[l] >= 0 {
            let n = (l << 4 + Int(m.places[l])) & 31, k = layout.band(y + h + Int(m.v[l * 2 + 1]) >> 2 + 4)
            if k < known[n] { continue }
            let f = lists[l][Int(m.places[l])].frame
            known[n] = f.count
            if k >= known[n] { missing = (f, k); return nil }
        }
        let from = at4(x, y)
        for j in 0..<h / 4 { for i in 0..<w / 4 { moved[from + j * wide4 + i] = m } }
        markDone(x, y, w, h)
        bring(m, x, y, w, h)
        return isMerged
    }
    private mutating func readChange() -> V {
        let a = flag(Place.change), b = flag(Place.change), a1 = a && flag(Place.change + 1), b1 = b && flag(Place.change + 1)
        var v = V.zero
        for i in 0..<2 where i == 0 ? a : b {
            var n = 1
            if i == 0 ? a1 : b1 {
                var k = 1
                n = 2
                while k < 20, reader.even() == 1 { n += 1 << k; k += 1 }
                n += reader.even(k)
            }
            v[i] = Int16(truncatingIfNeeded: reader.even() == 1 ? -n : n)
        }
        return v
    }
    /// Whether a piece near this one is there, and moved.
    @inline(__always) private mutating func hasMoved(_ x: Int, _ y: Int) -> Bool { isThere(x, y) && notes[at4(x, y)] & 2 == 0 }

    /// What a piece can be like, up to the one that is wanted.
    private mutating func merge(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ index: Int, _ shape: Int, _ wanted: Int) {
        let log = look.mergeLog, isTwo = part.kind == .two
        var count = 0
        // Pieces that are found at the same time can't know of each other.
        @inline(__always) func isFree(_ a: Int, _ b: Int) -> Bool { a >> log != x >> log || b >> log != y >> log }
        @inline(__always) func at(_ a: Int, _ b: Int) -> Moved? { isFree(a, b) && hasMoved(a, b) ? moved[at4(a, b)] : nil }
        let isSecondRight = index == 1 && (shape == 2 || shape == 6 || shape == 7), isSecondBelow = index == 1 && (shape == 1 || shape == 4 || shape == 5)
        let a1 = isSecondRight ? nil : at(x - 1, y + h - 1)
        if let a1 { merged[count] = a1; count += 1 }
        let b1 = isSecondBelow ? nil : at(x + w - 1, y - 1)
        if let b1, a1 != b1 { merged[count] = b1; count += 1 }
        if let b0 = at(x + w, y - 1), b0 != b1 { merged[count] = b0; count += 1 }
        if let a0 = at(x - 1, y + h), a0 != a1 { merged[count] = a0; count += 1 }
        if count < 4, let b2 = at(x - 1, y - 1), b2 != a1, b2 != b1 { merged[count] = b2; count += 1 }
        if count > wanted { return }
        if count < part.merges, part.hasMotion {
            var m = Moved()
            for l in 0..<(isTwo ? 2 : 1) { if let v = earlierMotion(x, y, w, h, l, 0) { m.places[l] = 0; m.v[l * 2] = v.x; m.v[l * 2 + 1] = v.y } }
            if m.places[0] >= 0 || m.places[1] >= 0 { merged[count] = m; count += 1 }
        }
        if count > wanted { return }
        if isTwo, count > 1, count < part.merges {
            let all = count, pairs: [(Int, Int)] = [(0, 1), (1, 0), (0, 2), (2, 0), (1, 2), (2, 1), (0, 3), (3, 0), (1, 3), (3, 1), (2, 3), (3, 2)]
            for (i, j) in pairs.prefix(all * (all - 1)) {
                let a = merged[i], b = merged[j]
                guard a.places[0] >= 0, b.places[1] >= 0 else { continue }
                if lists[0][Int(a.places[0]) % lists[0].count].order == lists[1][Int(b.places[1]) % lists[1].count].order, a.v.lowHalf == b.v.highHalf { continue }
                merged[count] = Moved(v: SIMD4(lowHalf: a.v.lowHalf, highHalf: b.v.highHalf), places: SIMD2(a.places[0], b.places[1]))
                count += 1
                if count == part.merges { break }
            }
        }
        var k = 0
        let most = isTwo ? min(part.counts[0], part.counts[1]) : part.counts[0]
        while count < part.merges { let p = Int8(k < most ? k : 0); merged[count] = Moved(places: SIMD2(p, isTwo ? p : -1)); count += 1; k += 1 }
    }
    /// How the same place of another picture had moved, as much as it would be from this one.
    private mutating func earlierMotion(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ l: Int, _ place: Int) -> V? {
        guard let frame = earlier, place < lists[l].count else { return nil }
        let r = lists[l][place], wide16 = (film.width + 15) / 16
        func at(_ a: Int, _ b: Int) -> V? {
            let band = frame.layout.band(b), i = (b >> 4 - band * frame.layout.high / 16) * wide16 + a >> 4
            if band != motionBand { motionBand = band; motionThen = frame.band(band).settled }
            guard i < motionThen.count else { return nil }
            let s = motionThen[i]
            if s.kinds[0] < 0, s.kinds[1] < 0 { return nil }
            let k = s.kinds[0] < 0 ? 1 : s.kinds[1] < 0 ? 0 : isAllBefore ? l : part.isMotionFromFirst ? 1 : 0
            if (s.kinds[k] == 1) != r.isLong { return nil }
            let v = V(s.v[k * 2], s.v[k * 2 + 1]), then = frame.order - Int(s.orders[k]), now = now - r.order
            return r.isLong || then == now || then == 0 ? v : Self.stretched(v, now, then)
        }
        let a = x + w, b = y + h
        if y >> film.tree == b >> film.tree, a < film.width, b < film.height, let v = at(a, b) { return v }
        return at(x + w / 2, y + h / 2)
    }
    /// A motion over one time as it would be over another.
    static func stretched(_ v: V, _ now: Int, _ then: Int) -> V {
        let d = min(max(then, -128), 127), b = min(max(now, -128), 127), s = min(max((b * ((16384 + abs(d) / 2) / d) + 32) >> 6, -4096), 4095)
        func one(_ v: Int16) -> Int16 { let p = s * Int(v), a = (abs(p) + 127) >> 8; return Int16(min(max(p < 0 ? -a : a, -32768), 32767)) }
        return V(one(v.x), one(v.y))
    }
    /// Where a piece is expected to have come from: like those at its left, above it, or in another picture.
    private mutating func expect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ l: Int, _ place: Int, _ isOther: Bool) -> V {
        guard place < lists[l].count else { return .zero }
        let r = lists[l][place]
        /// The motion of another piece if it came from the same picture, or, if `any`, as much as it would be from this one.
        func like(_ a: Int, _ b: Int, any: Bool) -> V? {
            let m = moved[at4(a, b)]
            for k in [l, 1 - l] where m.places[k] >= 0 {
                let o = lists[k][Int(m.places[k])], v = V(m.v[k * 2], m.v[k * 2 + 1])
                if !any { if o.order == r.order { return v } } else if o.isLong == r.isLong { return o.isLong || now == o.order ? v : Self.stretched(v, now - r.order, now - o.order) }
            }
            return nil
        }
        let left = [(x - 1, y + h), (x - 1, y + h - 1)].filter { hasMoved($0.0, $0.1) }, top = [(x + w, y - 1), (x + w - 1, y - 1), (x - 1, y - 1)].filter { hasMoved($0.0, $0.1) }
        var a: V?, b: V?
        for p in left { a = like(p.0, p.1, any: false); if a != nil { break } }
        if a == nil { for p in left { a = like(p.0, p.1, any: true); if a != nil { break } } }
        for p in top { b = like(p.0, p.1, any: false); if b != nil { break } }
        if left.isEmpty {
            if b != nil { a = b }
            b = nil
            for p in top { b = like(p.0, p.1, any: true); if b != nil { break } }
        }
        if a != nil, a == b { b = nil }
        let first = a ?? b, second = a != nil ? b : nil
        if let first, !isOther { return first }
        if let second { return second }
        let c = part.hasMotion ? earlierMotion(x, y, w, h, l, place) : nil
        return first == nil && isOther ? .zero : c ?? .zero
    }
    /// Takes pixels from where they were in other pictures.
    private mutating func bring(_ m: Moved, _ x: Int, _ y: Int, _ w: Int, _ h: Int) {
        let isBoth = m.places[0] >= 0 && m.places[1] >= 0, hasWeights = !part.weights[0].isEmpty
        for c in 0..<(film.colorKind > 0 ? 3 : 1) {
            // Most weights change nothing.
            let plain = Weight(factor: 1 &<< Int32(c == 0 ? part.brightShift : part.colorShift), offset: 0)
            let isWeighed = hasWeights && (m.places[0] >= 0 && part.weights[0][Int(m.places[0])].all[c] != plain || m.places[1] >= 0 && part.weights[1][Int(m.places[1])].all[c] != plain)
            let stride = c == 0 ? layout.stride : colorLayout, at = c == 0 ? layout.start &+ y &* stride &+ x : layout.colorStart &+ y / 2 &* stride &+ x / 2
            if !isBoth, !isWeighed {
                // Whole pixels are only copied.
                let l = m.places[0] >= 0 ? 0 : 1, v = V(m.v[l * 2], m.v[l * 2 + 1])
                if (v.x | v.y) & (c == 0 ? 3 : 7) == 0 {
                    let half = c == 0 ? 0 : 1, ch = h >> half
                    for r in Swift.stride(from: 0, to: ch, by: 32 >> half) {
                        let n = min(ch - r, 32 >> half), (k, i) = source(l << 4 + Int(m.places[l]), c, v, x, y + r << half, n)
                        WideBlocks.copy(pixels[k], i, stride, &planes[c], at + r * stride, stride, w >> half, n)
                    }
                    continue
                }
            }
            for l in 0..<2 where m.places[l] >= 0 {
                let v = V(m.v[l * 2], m.v[l * 2 + 1]), half = c == 0 ? 0 : 1, ch = h >> half, bits = c == 0 ? film.bits : film.colorBits, mask: Int16 = c == 0 ? 3 : 7
                // No more rows at once than bands have of those before them.
                for r in Swift.stride(from: 0, to: ch, by: 32 >> half) {
                    let n = min(ch - r, 32 >> half), (k, i) = source(l << 4 + Int(m.places[l]), c, v, x, y + r << half, n)
                    if l == 0 || !isBoth { WideBlocks.fetch(pixels[k], i, stride, Int(v.x & mask), Int(v.y & mask), w >> half, n, bits, isColor: c > 0, r, &first) }
                    else { WideBlocks.fetch(pixels[k], i, stride, Int(v.x & mask), Int(v.y & mask), w >> half, n, bits, isColor: c > 0, r, &second) }
                }
            }
            let cw = c == 0 ? w : w / 2, ch = c == 0 ? h : h / 2, bits = c == 0 ? film.bits : film.colorBits
            if isWeighed {
                let a = m.places[0] >= 0 ? part.weights[0][Int(m.places[0])].all[c] : part.weights[1][Int(m.places[1])].all[c], b = isBoth ? part.weights[1][Int(m.places[1])].all[c] : a
                WideBlocks.put(&first, &second, isBoth: isBoth, a, b, c == 0 ? part.brightShift : part.colorShift, &planes[c], at, stride, cw, ch, bits)
            } else { WideBlocks.put(&first, &second, isBoth: isBoth, &planes[c], at, stride, cw, ch, bits) }
        }
    }
    /// Where some rows of a block begin that moved: in which band of a picture in the lists, and where in it. Farther outside of a picture than
    /// this, all pixels are the same.
    private mutating func source(_ n: Int, _ c: Int, _ v: V, _ x: Int, _ y: Int, _ rows: Int) -> (band: Int, at: Int) {
        let l = layout, k: Int, at: Int
        if c == 0 {
            let row = min(max(y &+ Int(v.y) &>> 2, -36), l.height &+ 4)
            k = l.band(row &+ rows &+ 3); at = row &* l.stride &+ min(max(x &+ Int(v.x) &>> 2, -72), l.width &+ 8)
        } else {
            let row = min(max(y / 2 &+ Int(v.y) &>> 3, -18), l.height / 2 &+ 2)
            k = l.band(2 &* (row &+ rows &+ 1)); at = row &* l.colorStride &+ min(max(x / 2 &+ Int(v.x) &>> 3, -36), l.width / 2 &+ 4)
        }
        let i = n &* l.count &+ k
        if pixels[i].isEmpty { pixels[i] = lists[n &>> 4][n & 15].frame.band(k).wide }
        return (i, l.start(c, k) &+ at)
    }
}
