// Film/VP9Blocks.swift
// Makes the pictures of VP9 films.

/// Makes pictures, one after the other. Each is read as a whole first, since the next one can only be read after that.
struct VP9Maker: ~Copyable {
    private var reader = VP9Reader(), blocks: VP9Blocks?, layout: PictureLayout?, job: VP9Job?, isRead = false

    mutating func begin(_ j: VP9Job) {
        if layout != j.frame.layout { layout = j.frame.layout; blocks = VP9Blocks(j.frame.layout) }
        job = j; isRead = false
        blocks!.begin(j.look)
    }
    mutating func goOn() -> Progress {
        guard let j = job else { return .done }
        if !isRead {
            for case let f? in [j.odds, j.moves, j.map] where f.count == 0 { return .waits(f, 0) }
            j.frame.reading!.add(reader.read(j))
            isRead = true
            return .more
        }
        let p = blocks!.goOn(j, reader)
        if case .done = p { job = nil }
        return p
    }
}

/// Which edges of 64 by 64 pixels are softened, and how much.
private struct VP9Edges {
    /// A bit for each 8 by 8 pixels of brightness, and for each 16 by 16 of colour: for the edges at the left and above, by the size of the filter,
    /// and for those in the middle.
    var left = InlineArray<3, UInt64>(repeating: 0), above = InlineArray<3, UInt64>(repeating: 0), inside: UInt64 = 0
    var colorLeft = InlineArray<3, UInt64>(repeating: 0), colorAbove = InlineArray<3, UInt64>(repeating: 0), colorInside: UInt64 = 0
    var levels = InlineArray<64, UInt8>(repeating: 0)

    /// Bits for a number of rows, of which each has a number of columns.
    @inline(__always) private static func box(_ w: Int, _ h: Int, _ row: Int) -> UInt64 {
        let every: UInt64 = row == 8 ? 0x0101_0101_0101_0101 : 0x1111, all = row &* h >= 64 ? every : every & (1 &<< UInt64(row &* h) &- 1)
        return all &* (1 &<< UInt64(w) &- 1)
    }
    mutating func add(_ b: VP9Block) {
        let x = Int(b.x) & 7, y = Int(b.y) & 7, w = Int(b.wide), h = Int(b.high), size = Int(b.size), k = min(size, 2), at = UInt64(y &* 8 &+ x)
        for r in y..<y + h { for c in x..<x + w { levels[r &* 8 &+ c] = b.level } }
        let all = Self.box(w, h, 8), hasInside = !(b.isEmpty && b.from[0] > 0)
        above[k] |= Self.box(w, 1, 8) &<< at; left[k] |= Self.box(1, h, 8) &<< at
        if hasInside {
            above[k] |= (all & ([.max, .max, 0x00FF_00FF_00FF_00FF, 0x0000_00FF_0000_00FF] as InlineArray<4, UInt64>)[size]) &<< at
            left[k] |= (all & ([.max, .max, 0x5555_5555_5555_5555, 0x1111_1111_1111_1111] as InlineArray<4, UInt64>)[size]) &<< at
            if size == 0 { inside |= all &<< at }
        }
        // Of four small blocks, the first says how colours are.
        if x & 1 == 1 || y & 1 == 1 { return }
        let cw = (w &+ 1) &>> 1, ch = (h &+ 1) &>> 1, cs = Int(b.colorSize), ck = min(cs, 2), ca = UInt64(y &* 2 &+ x &>> 1), some = Self.box(cw, ch, 4)
        colorAbove[ck] |= Self.box(cw, 1, 4) &<< ca; colorLeft[ck] |= Self.box(1, ch, 4) &<< ca
        if hasInside {
            colorAbove[ck] |= (some & ([0xFFFF, 0xFFFF, 0x0F0F, 0x000F] as InlineArray<4, UInt64>)[cs]) &<< ca
            colorLeft[ck] |= (some & ([0xFFFF, 0xFFFF, 0x5555, 0x1111] as InlineArray<4, UInt64>)[cs]) &<< ca
            if cs == 0 { colorInside |= some &<< ca }
        }
    }
    /// Leaves out what is not in the picture, and decides which filter an edge gets.
    /// - Parameters:
    ///   - rows: How many rows of blocks there are from here on.
    ///   - isFirst: Whether this is where the picture begins, at the left and above.
    mutating func finish(rows: Int, columns: Int, isFirst: (left: Bool, above: Bool)) {
        // Larger blocks begin at every fourth, and at least the middle filter is used there.
        func widen(_ m: inout InlineArray<3, UInt64>, _ border: UInt64) { m[1] |= m[0] & border; m[0] &= ~border }
        widen(&left, 0x1111_1111_1111_1111); widen(&above, 0x0000_00FF_0000_00FF); widen(&colorLeft, 0x1111); widen(&colorAbove, 0x000F)
        func cut(_ all: UInt64, _ some: UInt64, _ someInside: UInt64) {
            for i in 0..<3 { left[i] &= all; above[i] &= all; colorLeft[i] &= some; colorAbove[i] &= some }
            inside &= all; colorInside &= someInside
        }
        /// The widest filter would reach out of the picture.
        func narrow(_ m: inout InlineArray<3, UInt64>, _ last: UInt64) { m[1] |= m[2] & last; m[2] &= ~last }
        if rows < 8 {
            let some = Self.box(4, (rows + 1) >> 1, 4)
            cut(Self.box(8, rows, 8), some, some)
            if rows == 1 { narrow(&colorAbove, 0xFFFF) } else if rows == 5 { narrow(&colorAbove, 0xFF00) }
        }
        if columns < 8 {
            cut(Self.box(columns, 8, 8), Self.box((columns + 1) >> 1, 4, 4), Self.box(columns >> 1, 4, 4))
            if columns == 1 { narrow(&colorLeft, 0xFFFF) } else if columns == 5 { narrow(&colorLeft, 0xCCCC) }
        }
        for i in 0..<3 {
            if isFirst.left { left[i] &= 0xFEFE_FEFE_FEFE_FEFE; colorLeft[i] &= 0xEEEE }
            if isFirst.above { above[i] &= ~0xFF; colorAbove[i] &= ~0xF }
        }
    }
}

struct VP9Blocks: ~Copyable {
    let layout: PictureLayout, across: Int, down: Int
    /// All three planes, one after the other, and where each has its first pixel and begins.
    private var pixels: [UInt16]
    private let starts: InlineArray<3, Int>, begins: InlineArray<3, Int>, strides: InlineArray<3, Int>
    /// The last lines of 64 rows, before they were softened, in the same order.
    private var lines: [UInt16], lineStarts: InlineArray<3, Int>
    /// Also what was used of other pictures already.
    private var room = [Int32](repeating: 0, count: 2048), wide: [UInt16] = [], bands: [[UInt16]] = [], edges: [VP9Edges]
    // How far it is.
    private var bits = 8, isLossless = false, isSoftened = false, row = 0, tile = 0, block = -1, number = 0, bandsOut = 0
    private let taps = VP9Tables.taps

    init(_ l: PictureLayout) {
        layout = l; across = (l.width + 7) >> 3; down = (l.height + 7) >> 3
        // Blocks can be larger than what is left of the picture.
        let size = l.size + 64 * l.stride, half = size / 4
        begins = [0, size, size + half]; starts = [l.start, size + l.colorStart, size + half + l.colorStart]; strides = [l.stride, l.colorStride, l.colorStride]
        pixels = [UInt16](repeating: 0, count: size + 2 * half + 16)
        lines = [UInt16](repeating: 0, count: 2 * l.stride); lineStarts = [0, l.stride, l.stride + l.colorStride]
        edges = [VP9Edges](repeating: VP9Edges(), count: (across + 7) >> 3)
    }
    mutating func begin(_ l: VP9Look) {
        bits = l.bits; isLossless = l.isLossless; isSoftened = l.level > 0
        row = 0; tile = 0; block = -1; bandsOut = 0; bands = [[UInt16]](repeating: [], count: 3 * layout.count)
    }

    /// Goes on until another band is done, or something of another picture is missing.
    mutating func goOn(_ j: VP9Job, _ r: borrowing VP9Reader) -> Progress {
        while row * 8 < down {
            while tile < r.columns {
                let part = r.parts[row * r.columns + tile]
                if block < 0 { block = part.blocks.lowerBound; number = part.numbers }
                while block < part.blocks.upperBound {
                    let b = r.blocks[block]
                    if b.from[0] > 0 {
                        for k in 0..<2 where b.from[k] > 0 {
                            let f = j.others[Int(b.from[k]) - 1], band = band(b, k, f, r.motions.span)
                            if band >= f.count { return .waits(f, band) }
                        }
                        move(j, b, r.motions.span)
                        if !b.isEmpty { add(b, r.numbers.span) }
                    } else { fill(b, r.numbers.span, r.firsts[tile]) }
                    if b.level > 0, isSoftened { edges[Int(b.x) >> 3].add(b) }
                    block += 1
                }
                tile += 1; block = -1
            }
            keep()
            soften(sharpness: j.look.sharpness)
            row += 1; tile = 0
            // The last rows of pixels still change with the next ones.
            if show(row * 8 >= down ? layout.height : row * 64 - 8, j) { return .more }
        }
        return .done
    }
    /// Gives away the bands that are complete with the first rows of pixels.
    private mutating func show(_ rows: Int, _ j: VP9Job) -> Bool {
        let before = bandsOut
        while bandsOut < layout.count, rows >= min((bandsOut + 1) * layout.high, layout.height) {
            var all: [UInt16] = []
            all.reserveCapacity(layout.size(bandsOut) + 16)
            for p in 0..<3 { layout.add(bandsOut, &pixels, from: begins[p], isColor: p > 0, to: &all) }
            // Several pixels are always read at once, even where fewer are left.
            for _ in 0..<16 { all.append(0) }
            j.frame.add(Band(wide: all))
            bandsOut += 1
        }
        return bandsOut > before
    }
    /// Remembers the last lines as they are before they are softened.
    private mutating func keep() {
        if (row + 1) * 8 >= down { return }
        for p in 0..<3 {
            let half = p > 0 ? 1 : 0, from = starts[p] + ((row * 64 + 64) >> half - 1) * strides[p], to = lineStarts[p]
            for x in 0..<across * 8 >> half { lines[to &+ x] = pixels[from &+ x] }
        }
    }

    // MARK: - Pixels

    /// Fills a block with what is around it, piece by piece, and adds the differences.
    /// - Parameter first: Where its tile begins.
    private mutating func fill(_ b: VP9Block, _ numbers: Span<UInt32>, _ first: Int) {
        let bits = bits, isLossless = isLossless, base = Int16(1 << (bits - 1)), x = Int(b.x), y = Int(b.y)
        var e = VP9Pixels.Line(repeating: 0), number = number
        for p in 0..<3 {
            let half = p > 0 ? 1 : 0, unit = 2 - half, size = Int(p > 0 ? b.colorSize : b.size), n = 1 << size, stride = strides[p]
            let px = unit * x, py = unit * y, all = unit * Int(b.wide), w = min(all, unit * across - px), h = min(unit * Int(b.high), unit * down - py), top = unit * row * 8, line = lineStarts[p], start = starts[p]
            let maxX = unit * across * 4 - 1, maxY = unit * down * 4 - 1, lines = lines.span
            var s = pixels.mutableSpan, d = s.mutableBytes
            for ty in Swift.stride(from: 0, to: h, by: n) {
                for tx in Swift.stride(from: 0, to: w, by: n) {
                    let cx = (px + tx) * 4, cy = (py + ty) * 4, at = start + cy * stride + cx, hasUp = py + ty > 0, hasLeft = tx > 0 || x > first
                    if hasUp {
                        let from = at - stride - cx, isLine = py + ty == top, more = n == 1 && tx + 1 < all ? 8 : 4 * n
                        for i in 0..<more {
                            let k = min(cx &+ i, maxX)
                            e[49 &+ i] = Int16(truncatingIfNeeded: isLine ? lines[line &+ k] : d.bytes.load(fromByteOffset: (from &+ k) &* 2, as: UInt16.self))
                        }
                        let last = e[48 + more]
                        for i in more..<max(8 * n, more) { e[49 &+ i] = last }
                        e[48] = !hasLeft ? base + 1 : Int16(truncatingIfNeeded: isLine ? lines[line &+ cx &- 1] : d.bytes.load(fromByteOffset: (at &- stride &- 1) &* 2, as: UInt16.self))
                    } else { for i in 0...8 * n { e[48 &+ i] = base - 1 } }
                    if hasLeft { for i in 0..<4 * n { e[47 &- i] = d.bytes.load(fromByteOffset: (at &- 1 &+ min(i, maxY &- cy) &* stride) &* 2, as: Int16.self) } } else { for i in 0..<4 * n { e[47 &- i] = base + 1 } }
                    let mode = p > 0 ? b.colorMode : b.modes[b.shape == 0 ? 0 : ty * 2 + tx]
                    VP9Pixels.fill(&e, Int(mode), 4 * n, hasUp: hasUp, hasLeft: hasLeft, bits, &d, at, stride)
                    if b.isEmpty { continue }
                    let count = Int(numbers[number])
                    if count > 0 { VP9Pixels.add(numbers, number + 1, count, size, p == 0 && size < 3 ? VP9Reader.turns(mode) : (false, false), isLossless: isLossless, bits, &room, &d, at, stride) }
                    number += 1 + count
                }
            }
        }
        self.number = number
    }
    /// Adds the differences to a block that came from other pictures.
    private mutating func add(_ b: VP9Block, _ numbers: Span<UInt32>) {
        let x = Int(b.x), y = Int(b.y), bits = bits, isLossless = isLossless
        var number = number
        for p in 0..<3 {
            let half = p > 0 ? 1 : 0, unit = 2 - half, size = Int(p > 0 ? b.colorSize : b.size), n = 1 << size, stride = strides[p], px = unit * x, py = unit * y
            let w = min(unit * Int(b.wide), unit * across - px), h = min(unit * Int(b.high), unit * down - py), start = starts[p]
            var s = pixels.mutableSpan, d = s.mutableBytes
            for ty in Swift.stride(from: 0, to: h, by: n) {
                for tx in Swift.stride(from: 0, to: w, by: n) {
                    let count = Int(numbers[number])
                    if count > 0 { VP9Pixels.add(numbers, number + 1, count, size, (false, false), isLossless: isLossless, bits, &room, &d, start + ((py + ty) * stride + px + tx) * 4, stride) }
                    number += 1 + count
                }
            }
        }
        self.number = number
    }

    // MARK: - From other pictures

    /// The last band that a block needs of another picture.
    private func band(_ b: VP9Block, _ k: Int, _ f: Frame, _ motions: Span<SIMD4<Int16>>) -> Int {
        if f.layout != layout { return f.count == f.layout.count ? 0 : f.layout.count - 1 }
        var m = Int(k == 0 ? b.motion.y : b.motion.w)
        if b.parts >= 0 { for i in 0..<4 { let v = motions[b.parts + i]; m = max(m, Int(k == 0 ? v.y : v.w)) } }
        return layout.band((Int(b.y) + Int(b.high)) * 8 + m >> 3 + 10)
    }
    /// Takes the pixels from where they were in one or two other pictures.
    private mutating func move(_ j: VP9Job, _ b: VP9Block, _ motions: Span<SIMD4<Int16>>) {
        for p in 0..<3 {
            let up = p > 0 ? 0 : 1, size = 4 << up
            if b.parts < 0 { move(j, p, b, 0, 0, Int(b.wide) * size, Int(b.high) * size, SIMD4<Int32>(truncatingIfNeeded: b.motion) &<< Int32(up)) }
            else if p == 0 { for i in 0..<4 { move(j, 0, b, (i & 1) * 4, (i >> 1) * 4, 4, 4, SIMD4<Int32>(truncatingIfNeeded: motions[b.parts + i]) &<< 1) } }
            else {
                // Colours have the mean of all four.
                var s = SIMD4<Int32>.zero
                for i in 0..<4 { s = s &+ SIMD4<Int32>(truncatingIfNeeded: motions[b.parts + i]) }
                move(j, p, b, 0, 0, 4, 4, SIMD4(mean(s.x), mean(s.y), mean(s.z), mean(s.w)))
            }
        }
        func mean(_ v: Int32) -> Int32 { (v < 0 ? v - 2 : v + 2) / 4 }
    }
    /// Fills one piece of a plane, from both pictures if there are two.
    ///
    /// Eight pixels are written at once, so of four small ones each has to be done before the next.
    /// - Parameter m: In sixteenths of a pixel of the plane.
    private mutating func move(_ j: VP9Job, _ p: Int, _ b: VP9Block, _ dx: Int, _ dy: Int, _ w: Int, _ h: Int, _ m: SIMD4<Int32>) {
        let size = p > 0 ? 4 : 8, wide = min(w, (across - Int(b.x)) * size), high = min(h, (down - Int(b.y)) * size)
        for k in 0..<(b.from[1] > 0 ? 2 : 1) {
            let f = j.others[Int(b.from[k]) - 1], m = k == 0 ? SIMD2(Int(m.x), Int(m.y)) : SIMD2(Int(m.z), Int(m.w))
            if f.layout == layout { piece(j, f, Int(b.from[k]) - 1, p, b, dx, dy, wide, high, m, isSecond: k == 1) } else { scaled(j, f, p, b, dx, dy, w, h, m, isSecond: k == 1) }
        }
    }
    @inline(__always) private func factors(_ filter: UInt8, _ m: Int) -> VP9Pixels.Taps? {
        if m & 15 == 0 { return nil }
        return taps.span.bytes.load(fromByteOffset: (Int(filter) &* 128 &+ (m & 15) &* 8) &* 2, as: VP9Pixels.Taps.self)
    }
    /// A piece of one plane, by sixteenths of a pixel.
    private mutating func piece(_ j: VP9Job, _ f: Frame, _ from: Int, _ p: Int, _ b: VP9Block, _ dx: Int, _ dy: Int, _ w: Int, _ h: Int, _ m: SIMD2<Int>, isSecond: Bool) {
        let half = p > 0 ? 1 : 0, px = Int(b.x) &* (8 &>> half) &+ dx, py = Int(b.y) &* (8 &>> half) &+ dy, stride = strides[p], high = 16 &>> half, across = factors(b.filter, m.x), down = factors(b.filter, m.y)
        // Farther outside than this, all pixels are the same.
        let sx = min(max(px &+ m.x &>> 4, -w &- 5), (layout.width &+ half) &>> half &+ 2)
        let bottom = (layout.height &+ half) &>> half
        var y = 0
        while y < h {
            // As many rows as have all that they need in one band. Far above the picture those are few, and otherwise at least as many.
            let first = py &+ y &+ m.y &>> 4, sy = min(max(first, 0 &- high &- 4), bottom &+ 2), k = layout.band((sy &+ min(h &- y, high) &+ 3) &<< half)
            let end = k == layout.count &- 1 ? bottom &+ layout.room &>> half : (k &+ 1) &* (layout.high &>> half), n = min(h &- y, first < sy ? high : end &- 4 &- sy), place = from &* layout.count &+ k
            if bands[place].isEmpty { bands[place] = f.band(k).wide }
            let all = bands[place]
            var s = pixels.mutableSpan, d = s.mutableBytes
            VP9Pixels.fetch(all.span.bytes, layout.start(p, k) &+ sy &* stride &+ sx, across, down, w, n, bits, isSecond: isSecond, &d, starts[p] &+ (py &+ y) &* stride &+ px, stride)
            y &+= n
        }
    }
    /// The same from a picture of another size.
    private mutating func scaled(_ j: VP9Job, _ f: Frame, _ p: Int, _ b: VP9Block, _ dx: Int, _ dy: Int, _ w: Int, _ h: Int, _ m: SIMD2<Int>, isSecond: Bool) {
        let half = p > 0 ? 1 : 0, l = f.layout, block = SIMD2(Int(b.x), Int(b.y)) &* (8 >> half), size = SIMD2(Int(b.wide), Int(b.high)) &* (8 >> half), at = block &+ SIMD2(dx, dy)
        let own = SIMD2(layout.width, layout.height), other = SIMD2(l.width, l.height), factor = SIMD2((other.x << 14) / own.x, (other.y << 14) / own.y)
        // Motion doesn't lead farther out of the picture than a block is large.
        let low = (SIMD2(repeating: 0) &- block &- size &- 4) &* 16, high = (SIMD2(across, down) &* (8 >> half) &- block &+ 4) &* 16 &- 16
        let v = SIMD2(min(max(m.x, low.x), high.x), min(max(m.y, low.y), high.y))
        func scale(_ a: SIMD2<Int>) -> SIMD2<Int> { SIMD2((a.x * factor.x) >> 14, (a.y * factor.y) >> 14) }
        let step = scale(SIMD2(repeating: 16)), luma = (block &<< SIMD2(repeating: half)) &+ SIMD2(dx, dy)
        let start = (scale(at) &* 16) &+ scale(v) &+ (scale(luma &* 16) & 15)
        let last = SIMD2((l.width + half) >> half - 1, (l.height + half) >> half - 1), most = 1 << bits - 1, taps = taps.span
        // Across first, then down.
        let rows = ((h - 1) * step.y + 15) >> 4 + 8
        if wide.count < rows * w { wide = [UInt16](repeating: 0, count: rows * w) }
        for r in 0..<rows {
            let (from, i) = f.row(p, min(max(start.y >> 4 + r - 3, 0), last.y)), all = from.wide, s = all.span
            for c in 0..<w {
                let q = start.x + step.x * c, t = Int(b.filter) * 128 + (q & 15) * 8
                var sum = 64
                for k in 0..<8 { sum &+= Int(taps[t &+ k]) &* Int(s[i &+ min(max(q &>> 4 &+ k &- 3, 0), last.x)]) }
                wide[r &* w &+ c] = UInt16(truncatingIfNeeded: min(max(sum &>> 7, 0), most))
            }
        }
        let to = starts[p] + at.y * strides[p] + at.x
        for r in 0..<h {
            let q = start.y & 15 + step.y * r, t = Int(b.filter) * 128 + (q & 15) * 8
            for c in 0..<w {
                var sum = 64
                for k in 0..<8 { sum &+= Int(taps[t &+ k]) &* Int(wide[(q &>> 4 &+ k) &* w &+ c]) }
                let v = min(max(sum &>> 7, 0), most), i = to &+ r &* strides[p] &+ c
                pixels[i] = UInt16(truncatingIfNeeded: isSecond ? (Int(pixels[i]) &+ v &+ 1) &>> 1 : v)
            }
        }
    }

    // MARK: - Softer edges

    /// Softens the edges of 64 rows.
    private mutating func soften(sharpness: Int) {
        let rows = min(down - row * 8, 8), bits = bits
        if !isSoftened { return }
        let soft = InlineArray<64, VP9Pixels.Softness> { VP9Pixels.Softness(level: $0, sharpness: sharpness, bits: bits) }
        for c in edges.indices {
            edges[c].finish(rows: rows, columns: min(across - c * 8, 8), isFirst: (c == 0, row == 0))
            let e = edges[c]
            edges[c] = VP9Edges()
            for p in 0..<3 {
                let half = p > 0 ? 1 : 0, stride = strides[p], at = starts[p] + (row * stride + c) * (64 >> half), per = 8 >> half, count = (rows + half) >> half
                let left = p > 0 ? e.colorLeft : e.left, above = p > 0 ? e.colorAbove : e.above, inside = p > 0 ? e.colorInside : e.inside
                var s = pixels.mutableSpan, d = s.mutableBytes
                // First all that stand, then those that lie.
                for r in 0..<count {
                    for k in 0..<per {
                        let bit = UInt64(1) &<< UInt64(r &* per &+ k), i = at &+ (r &* stride &+ k) &* 8
                        if (left[0] | left[1] | left[2] | inside) & bit == 0 { continue }
                        let own = soft[Int(e.levels[(r &* 8 &+ k) &<< half]) & 63]
                        if left[2] & bit != 0 { VP9Pixels.softenStanding(&d, i, stride, 16, own, bits) } else if left[1] & bit != 0 { VP9Pixels.softenStanding(&d, i, stride, 8, own, bits) }
                        else if left[0] & bit != 0 { VP9Pixels.softenStanding(&d, i, stride, 4, own, bits) }
                        if inside & bit != 0 { VP9Pixels.softenStanding(&d, i &+ 4, stride, 4, own, bits) }
                    }
                }
                // There is no edge for colours in the middle of the last row, if only half of that is in the picture.
                let isHalf = p > 0 && rows & 1 == 1
                for r in 0..<count {
                    for k in 0..<per {
                        let bit = UInt64(1) &<< UInt64(r &* per &+ k), i = at &+ (r &* stride &+ k) &* 8, hasInside = inside & bit != 0 && !(isHalf && r == count &- 1)
                        if (above[0] | above[1] | above[2]) & bit == 0 && !hasInside { continue }
                        let own = soft[Int(e.levels[(r &* 8 &+ k) &<< half]) & 63]
                        if above[2] & bit != 0 { VP9Pixels.softenLying(&d, i, stride, 16, own, bits) } else if above[1] & bit != 0 { VP9Pixels.softenLying(&d, i, stride, 8, own, bits) }
                        else if above[0] & bit != 0 { VP9Pixels.softenLying(&d, i, stride, 4, own, bits) }
                        if hasInside { VP9Pixels.softenLying(&d, i &+ 4 &* stride, stride, 4, own, bits) }
                    }
                }
            }
        }
    }
}
