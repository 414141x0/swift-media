// Film/AV1Blocks.swift
// Makes the pictures of AV1 films.

/// Makes pictures, one after the other. Each is read as a whole first, since the next one can only be read after that.
struct AV1Maker: ~Copyable {
    private var reader = AV1Reader(), blocks: AV1Blocks?, layout: PictureLayout?, job: AV1Job?, isRead = false

    mutating func begin(_ j: AV1Job) {
        if layout != j.frame.layout { layout = j.frame.layout; blocks = AV1Blocks(j.frame.layout) }
        job = j; isRead = false
        blocks!.begin(j)
    }
    mutating func goOn() -> Progress {
        guard let j = job else { return .done }
        if !isRead {
            if let f = j.odds, f.count == 0 { return .waits(f, 0) }
            if let f = j.map, f.count == 0 { return .waits(f, 0) }
            for f in j.fields where f.frame.count == 0 { return .waits(f.frame, 0) }
            j.frame.reading!.add(reader.read(j))
            isRead = true
            return .more
        }
        let p = blocks!.goOn(j, reader)
        if case .done = p { job = nil }
        return p
    }
}

struct AV1Blocks: ~Copyable {
    typealias Way = AV1Block.Way
    let layout: PictureLayout
    /// How many four by four pixels there are.
    var across = 0, down = 0
    /// All three planes, one after the other, and where each has its first pixel and begins.
    var pixels: [UInt16]
    let starts: InlineArray<3, Int>, begins: InlineArray<3, Int>, strides: InlineArray<3, Int>
    /// The last lines of a row of blocks, before they were softened, in the same order.
    private var lines: [UInt16], lineStarts: InlineArray<3, Int>
    /// What a picture becomes when it is cleaned, stretched and repaired, as far as that is done.
    var cleaned: [UInt16] = [], wide: [UInt16] = [], cleanedWide: [UInt16] = [], repaired: [UInt16] = []
    /// What comes from other pictures before both become one, with 128 numbers for each row, and how much there is of each.
    private var first = [Int16](repeating: 0, count: 128 * 128 + 16), second = [Int16](repeating: 0, count: 128 * 128 + 16), mask = [UInt8](repeating: 0, count: 130 * 128)
    private var room = [Int16](repeating: 0, count: 160 * 144), transforms = AV1Transforms(), bands: [[UInt16]] = [], wedges: AV1Wedges?
    /// Which blocks were made of the largest one that is just being made, and around it: a bit for each four pixels of a row.
    private var made = InlineArray<3, InlineArray<34, UInt64>>(repeating: InlineArray(repeating: 0))
    // How far it is.
    var bits = 8, row = 0, log = 4
    private var tile = 0, block = -1, number = 0, bandsOut = 0, corner = SIMD2(-1, -1)
    /// How each of the others is bent, if it is and that can be done, and which have another size.
    private var slants = InlineArray<8, SIMD4<Int32>?>(repeating: nil), isScaled: UInt8 = 0
    private let taps = AV1Tables.filters.map({ $0 &>> 1 }), bends = AV1Tables.bends, fades = AV1Tables.fades, smooth = AV1Tables.smooth, edges = AV1Tables.edgeWeights, slopes = AV1Tables.slopes
    var softness: [AV1Softness] = [], softens = false, isGray = false
    /// What is repaired, and what comes out in the end. And what that needs: some rows, and sums of them.
    var beforeRepairs = AV1Stage.pixels, last = AV1Stage.pixels, stripe: [UInt16] = [], sums: [Int32] = []

    init(_ l: PictureLayout) {
        layout = l
        // Blocks can be larger than what is left of the picture.
        let size = l.size + 128 * l.stride, half = size / 4
        begins = [0, size, size + half]; starts = [l.start, size + l.colorStart, size + half + l.colorStart]; strides = [l.stride, l.colorStride, l.colorStride]
        pixels = [UInt16](repeating: 0, count: size + 2 * half + 16)
        lines = [UInt16](repeating: 0, count: 2 * l.stride + 16); lineStarts = [0, l.stride, l.stride + l.colorStride]
    }
    mutating func begin(_ j: AV1Job) {
        let l = j.look
        bits = j.film.bits; log = j.film.isLarge ? 5 : 4; across = l.across; down = l.down
        row = 0; tile = 0; block = -1; bandsOut = 0; bands = [[UInt16]](repeating: [], count: 7 * layout.count)
        isScaled = 0
        for (i, f) in j.others.enumerated() {
            if f.layout.width != l.width || f.layout.height != l.height { isScaled |= 2 << UInt8(i) }
            slants[i + 1] = l.bend[i + 1].kind.rawValue > 1 && !l.isWholeMotion && isScaled >> UInt8(i + 1) & 1 == 0 ? l.bend[i + 1].slants : nil
        }
        isGray = j.film.isGray
        if isGray { let v = UInt16(1 << (bits - 1)); for i in begins[1]..<pixels.count { pixels[i] = v } }
        beginSmoothing(l)
    }

    /// Goes on until another band is done, or something of another picture is missing.
    mutating func goOn(_ j: AV1Job, _ r: borrowing AV1Reader) -> Progress {
        let tiles = j.look.columns.count - 1, size = 1 << log
        while row << log < down {
            while tile < tiles {
                let part = r.parts[row * tiles + tile]
                if block < 0 { block = part.blocks.lowerBound; number = part.numbers; corner = SIMD2(-1, -1) }
                while block < part.blocks.upperBound {
                    let b = r.blocks[block]
                    if b.isMoved, !b.isCopy, let (f, band) = missing(j, r, b) { return .waits(f, band) }
                    let c = SIMD2(Int(b.x) >> log, Int(b.y) >> log)
                    if c != corner { corner = c; enter(j.look, c) }
                    make(j, r, b)
                    block += 1
                }
                tile += 1; block = -1
            }
            keep()
            finish(j, r)
            row += 1; tile = 0
            // The last rows of pixels still change with the next ones.
            if show(row << log >= down ? layout.height : row * size * 4 - 8, j) { return .more }
        }
        return .done
    }
    /// Gives away the bands that are complete with the first rows of pixels.
    private mutating func show(_ rows: Int, _ j: AV1Job) -> Bool {
        let before = bandsOut
        while bandsOut < layout.count, rows >= min((bandsOut + 1) * layout.high, layout.height) {
            var all: [UInt16] = []
            all.reserveCapacity(layout.size(bandsOut) + 16)
            for p in 0..<3 {
                switch last {
                case .pixels: layout.add(bandsOut, &pixels, from: begins[p], isColor: p > 0, to: &all)
                case .cleaned: layout.add(bandsOut, &cleaned, from: begins[p], isColor: p > 0, to: &all)
                case .wide: layout.add(bandsOut, &wide, from: begins[p], isColor: p > 0, to: &all)
                case .cleanedWide: layout.add(bandsOut, &cleanedWide, from: begins[p], isColor: p > 0, to: &all)
                case .repaired: layout.add(bandsOut, &repaired, from: begins[p], isColor: p > 0, to: &all)
                }
            }
            // Several pixels are always read at once, even where fewer are left.
            for _ in 0..<16 { all.append(0) }
            j.frame.add(Band(wide: all))
            bandsOut += 1
        }
        return bandsOut > before
    }
    /// Remembers the last lines as they are before they are softened.
    private mutating func keep() {
        let y = (row + 1) << log
        if y >= down { return }
        for p in 0..<3 {
            let half = p > 0 ? 1 : 0, from = starts[p] + (y * 4 >> half - 1) * strides[p], to = lineStarts[p]
            for x in 0..<across * 4 >> half { lines[to &+ x] = pixels[from &+ x] }
        }
    }

    // MARK: - Blocks

    /// Another one of the largest blocks begins.
    private mutating func enter(_ l: AV1Look, _ c: SIMD2<Int>) {
        let x = c.x << log, y = c.y << log
        var right = across, bottom = down
        for e in l.columns where e > x { right = min(right, e) }
        for e in l.rows where e > y { bottom = min(bottom, e) }
        for p in 0..<3 {
            let half = p > 0 ? 1 : 0, n = (1 << log) >> half, w = (right - x) >> half, h = (bottom - y) >> half
            for i in 0..<34 { made[p][i] = 0 }
            made[p][0] = 1 << UInt64(min(w + 1, n + 2)) - 1
            for i in 0..<min(h, n) { made[p][i + 1] = 1 }
        }
    }
    /// Remembers that some four by four pixels are there.
    @inline(__always) private mutating func mark(_ p: Int, _ x: Int, _ y: Int, _ w: Int, _ h: Int) {
        let half = p > 0 ? 1 : 0, m = (1 &<< log) &>> half &- 1, cx = x & m, cy = y & m, bits: UInt64 = (1 &<< UInt64(w) &- 1) &<< UInt64(cx &+ 1)
        for i in cy &+ 1..<min(cy &+ 1 &+ h, 34) { made[p][i] |= bits }
    }
    @inline(__always) private mutating func isMade(_ p: Int, _ x: Int, _ y: Int, _ dx: Int, _ dy: Int) -> Bool {
        let half = p > 0 ? 1 : 0, m = (1 &<< log) &>> half &- 1
        return made[p][(y & m) &+ dy &+ 1] &>> UInt64((x & m) &+ dx &+ 1) & 1 == 1
    }

    private mutating func make(_ j: AV1Job, _ r: borrowing AV1Reader, _ b: AV1Block) {
        let x = Int(b.x), y = Int(b.y), planes = b.hasColor ? 3 : 1
        if b.isMoved {
            for p in 0..<planes { move(j, r, b, p) }
            for p in 0..<planes { let h = p > 0 ? 1 : 0; mark(p, x >> h, y >> h, max(b.wide >> h, 1), max(b.high >> h, 1)) }
            if b.isEmpty { return }
        }
        // The order is the one in which the numbers are.
        for cy in stride(from: 0, to: b.high, by: 16) { for cx in stride(from: 0, to: b.wide, by: 16) {
            let w = min(b.wide, 16), h = min(b.high, 16)
            if b.isMoved, !b.isLossless { tree(r, b, x + cx, y + cy, min(Int(b.logs.x), 4), min(Int(b.logs.y), 4)) } else {
                let tw = Int(b.transform) & 7, th = Int(b.transform) >> 3
                for ty in stride(from: y + cy, to: min(y + cy + h, down), by: 1 << th) { for tx in stride(from: x + cx, to: min(x + cx + w, across), by: 1 << tw) { part(j, r, b, 0, tx, ty, tw, th) } }
            }
            if !b.hasColor { continue }
            let (tw, th) = b.colorTransform, cw = max(w >> 1, 1), ch = max(h >> 1, 1), sx = (x + cx) >> 1, sy = (y + cy) >> 1
            for p in 1..<3 {
                for ty in stride(from: sy, to: min(sy + ch, down >> 1), by: 1 << th) { for tx in stride(from: sx, to: min(sx + cw, across >> 1), by: 1 << tw) { part(j, r, b, p, tx, ty, tw, th) } }
            }
        } }
    }
    private mutating func tree(_ r: borrowing AV1Reader, _ b: AV1Block, _ x: Int, _ y: Int, _ w: Int, _ h: Int) {
        if x >= across || y >= down { return }
        let t = Int(r.sizes[y * across + x])
        if w <= t & 7, h <= t >> 3 { add(r, b, 0, x, y, w, h); return }
        let sw = w >= h ? w - 1 : w, sh = h >= w ? h - 1 : h
        for i in stride(from: 0, to: 1 << h, by: 1 << sh) { for k in stride(from: 0, to: 1 << w, by: 1 << sw) { tree(r, b, x + k, y + i, sw, sh) } }
    }
    /// Adds the differences of one transform, if there are any.
    private mutating func add(_ r: borrowing AV1Reader, _ b: AV1Block, _ p: Int, _ x: Int, _ y: Int, _ lw: Int, _ lh: Int) {
        let head = Int(r.numbers[number]), count = head & 0xFFFF, stride = strides[p], at = starts[p] + y * 4 * stride + x * 4
        if count > 0 {
            var s = pixels.mutableSpan, d = s.mutableBytes
            transforms.add(r.numbers.span, number + 1, count, head >> 16, lw, lh, isLossless: b.isLossless, bits, &d, at, stride)
        }
        number += 1 + count
    }
    /// Fills as much as one transform has, and adds the differences.
    private mutating func part(_ j: AV1Job, _ r: borrowing AV1Reader, _ b: AV1Block, _ p: Int, _ x: Int, _ y: Int, _ lw: Int, _ lh: Int) {
        if !b.isMoved {
            let half = p > 0 ? 1 : 0, w = 4 << lw, h = 4 << lh, stride = strides[p], at = starts[p] + y * 4 * stride + x * 4
            if b.palettes[half] > 0 {
                let first = Int(b.palette) + p * 8, line = max(b.wide * 4 >> half, 4), from = Int(r.places[Int(b.palette) / 24][half]) + ((y - Int(b.y) >> half) * line + x - Int(b.x) >> half) * 4
                for r1 in 0..<h { for c in 0..<w { pixels[at &+ r1 &* stride &+ c] = r.palettes[first &+ Int(r.indices[from &+ r1 &* line &+ c])] } }
            } else {
                let follows = p > 0 && b.colorMode == 13, isFirstRow = y == Int(b.y) >> half, isFirstColumn = x == Int(b.x) >> half
                fill(j, r, b, p, follows ? 0 : Int(p > 0 ? b.colorMode : b.mode), p > 0 ? Int(b.colorAngle) : Int(b.angle), x, y, w, h, hasUp: !isFirstRow || (p > 0 ? b.hasColorUp : b.hasUp), hasLeft: !isFirstColumn || (p > 0 ? b.hasColorLeft : b.hasLeft),
                     smooth: p > 0 ? 0 : Int(b.smooth))
                if follows, b.follows[p - 1] != 0 {
                    // How far brightness reaches: to the end of its last transform.
                    let tw = 1 << (Int(b.transform) & 7), th = 1 << (Int(b.transform) >> 3), cols = min(b.wide, across - Int(b.x)), rows = min(b.high, down - Int(b.y))
                    let end = SIMD2(Int(b.x) + (cols + tw - 1) / tw * tw, Int(b.y) + (rows + th - 1) / th * th) &* 4 &- SIMD2(x, y) &* 8
                    // Brightness and colours don't touch each other, but both are in one array.
                    let from = starts[0] + y * 8 * strides[0] + x * 8
                    follow(from, end, Int(b.follows[p - 1]), w, h, at, stride)
                }
            }
            mark(p, x, y, 1 << lw, 1 << lh)
            if b.isEmpty { return }
        }
        add(r, b, p, x, y, lw, lh)
    }
    private mutating func follow(_ from: Int, _ end: SIMD2<Int>, _ factor: Int, _ w: Int, _ h: Int, _ at: Int, _ stride: Int) {
        var mean = 0
        AV1Pixels.gather(pixels.span.bytes, from, strides[0], end, w, h, &room, &mean)
        var s = pixels.mutableSpan, d = s.mutableBytes
        AV1Pixels.follow(room.span.bytes, mean, factor, w, h, bits, &d, at, stride)
    }

    // MARK: - From around a block

    /// Fills a rectangle with what is around it.
    /// - Parameters:
    ///   - mode: Which way: 0 is the mean, up to 8 it has a direction, up to 11 it fades, and 12 is whatever is nearest.
    ///   - x: Where it is, in units of 4 pixels of its plane. `w` and `h` are in pixels.
    private mutating func fill(_ j: AV1Job, _ r: borrowing AV1Reader, _ b: AV1Block, _ p: Int, _ mode: Int, _ angle: Int, _ x: Int, _ y: Int, _ w: Int, _ h: Int, hasUp: Bool, hasLeft: Bool, smooth way: Int = 0) {
        let half = p > 0 ? 1 : 0, stride = strides[p], at = starts[p] + y * 4 * stride + x * 4, maxX = across * 4 >> half - 1, maxY = down * 4 >> half - 1, px = x * 4, py = y * 4
        let degrees = mode >= 1 && mode <= 8 ? ([90, 180, 45, 135, 113, 157, 203, 67] as InlineArray<8, Int>)[mode - 1] + angle * 3 : 0
        var a = AV1Pixels.Line(repeating: 0), l = AV1Pixels.Line(repeating: 0)
        // Some directions also need what is farther to the right, or farther down.
        let farUp = degrees > 0 && degrees < 90 && isMade(p, x, y, w >> 2, -1) ? 2 * w : w, farDown = degrees > 180 && isMade(p, x, y, -1, h >> 2) ? 2 * h : h
        do {
            let s = pixels.span.bytes, n = w + h, base = Int16(1 << (bits - 1)), hasLine = y & ((1 << log) >> half - 1) == 0
            @inline(__always) func pixel(_ i: Int) -> Int16 { s.load(fromByteOffset: i &* 2, as: Int16.self) }
            if hasUp {
                // Those above the largest blocks have become softer.
                let line = lines.span.bytes, count = min(n, min(maxX, px + farUp - 1) - px + 1)
                var m = a.mutableSpan, o = m.mutableBytes, i = 0
                let last: Int16
                if hasLine {
                    let from = lineStarts[p] + px
                    while i < count { AV1Pixels.store(AV1Pixels.load(line, from &+ i), &o, 16 &+ i); i &+= 8 }
                    last = line.load(fromByteOffset: (from + count - 1) * 2, as: Int16.self)
                    o.storeBytes(of: hasLeft ? line.load(fromByteOffset: (from - 1) * 2, as: Int16.self) : line.load(fromByteOffset: from * 2, as: Int16.self), toByteOffset: 30, as: Int16.self)
                } else {
                    let from = at - stride
                    while i < count { AV1Pixels.store(AV1Pixels.load(s, from &+ i), &o, 16 &+ i); i &+= 8 }
                    last = pixel(from + count - 1)
                    o.storeBytes(of: pixel(hasLeft ? from - 1 : from), toByteOffset: 30, as: Int16.self)
                }
                for k in 16 &+ count..<min(16 &+ n &+ 16, 160) { o.storeBytes(of: last, toByteOffset: k &* 2, as: Int16.self) }
            } else {
                let v = hasLeft ? pixel(at - 1) : base - 1
                for k in 16..<min(32 &+ n, 160) { a[k] = v }
                a[15] = hasLeft ? v : base
            }
            if hasLeft {
                let count = min(n, min(maxY, py + farDown - 1) - py + 1)
                for i in 0..<count { l[16 &+ i] = pixel(at &+ i &* stride &- 1) }
                let last = l[15 + count]
                for k in 16 &+ count..<min(32 &+ n, 160) { l[k] = last }
            } else {
                let v = hasUp ? a[16] : base + 1
                for k in 16..<min(32 &+ n, 160) { l[k] = v }
            }
            l[15] = a[15]
        }
        var isDouble = (above: false, left: false)
        if degrees > 0, degrees != 90, degrees != 180, j.film.softensEdges {
            if degrees > 90, degrees < 180, w + h >= 24 { let v = Int16(truncatingIfNeeded: (Int(l[16]) &* 5 &+ Int(a[15]) &* 6 &+ Int(a[16]) &* 5 &+ 8) &>> 4); a[15] = v; l[15] = v }
            let isSoft = isSmooth(r, b, p)
            if hasUp { AV1Pixels.soften(&a, min(w, maxX - px + 1) + (degrees < 90 ? h : 0) + 1, Self.strength(w + h, isSoft, abs(degrees - 90))) }
            if hasLeft { AV1Pixels.soften(&l, min(h, maxY - py + 1) + (degrees > 180 ? w : 0) + 1, Self.strength(w + h, isSoft, abs(degrees - 180))) }
            // What follows the last one is like that.
            for k in 16 + w + h..<32 + w + h { a[k] = a[15 + w + h]; l[k] = l[15 + w + h] }
            func doubles(_ d: Int) -> Bool { d > 0 && d < 40 && w + h <= (isSoft ? 8 : 16) }
            isDouble = (doubles(abs(degrees - 90)), doubles(abs(degrees - 180)))
            if isDouble.above { AV1Pixels.double(&a, w + (degrees < 90 ? h : 0), bits) }
            if isDouble.left { AV1Pixels.double(&l, h + (degrees > 180 ? w : 0), bits) }
        }
        var s = pixels.mutableSpan, d = s.mutableBytes
        if way > 0 { AV1Pixels.smooth(way - 1, a, l, w, h, bits, smooth.span, &d, at, stride); return }
        switch mode {
        case 0: AV1Pixels.fill(AV1Pixels.average(a, l, hasUp: hasUp, hasLeft: hasLeft, w, h, bits), w, h, &d, at, stride)
        case 9...11: AV1Pixels.fade(mode, a, l, w, h, fades.span, &d, at, stride)
        case 12: AV1Pixels.nearest(a, l, w, h, &d, at, stride)
        default:
            if degrees == 90 { AV1Pixels.down(a, w, h, &d, at, stride) } else if degrees == 180 { AV1Pixels.across(l, w, h, &d, at, stride) }
            else if degrees < 90 { AV1Pixels.slant(a, Int(slopes[degrees]), isDouble: isDouble.above, w, h, bits, &d, at, stride) }
            else if degrees > 180 { AV1Pixels.slantLeft(l, Int(slopes[270 - degrees]), isDouble: isDouble.left, w, h, bits, &room, &d, at, stride) }
            else { AV1Pixels.slant(a, l, Int(slopes[180 - degrees]), Int(slopes[degrees - 90]), isDouble, w, h, bits, &room, &d, at, stride) }
        }
    }
    /// Whether what is above or at the left fades from one side to the other.
    private mutating func isSmooth(_ r: borrowing AV1Reader, _ b: AV1Block, _ p: Int) -> Bool {
        let x = Int(b.x), y = Int(b.y)
        func fades(_ x: Int, _ y: Int) -> Bool { let k = r.blocks[Int(r.map[y * across + x])], m = p > 0 ? k.from.x > 0 ? 0 : k.colorMode : k.mode; return m >= 9 && m <= 11 }
        if p == 0 { return b.hasUp && fades(x, y - 1) || b.hasLeft && fades(x - 1, y) }
        return b.hasColorUp && fades(x | 1, y & ~1 - 1) || b.hasColorLeft && fades(x & ~1 - 1, y | 1)
    }
    /// How much softer a line is made, by how large the block is and how far its direction is from straight.
    private static func strength(_ size: Int, _ isSoft: Bool, _ d: Int) -> Int {
        if isSoft { return size <= 8 ? d >= 64 ? 2 : d >= 40 ? 1 : 0 : size <= 16 ? d >= 48 ? 2 : d >= 20 ? 1 : 0 : size <= 24 ? d >= 4 ? 3 : 0 : 3 }
        return size <= 8 ? d >= 56 ? 1 : 0 : size <= 16 ? d >= 40 ? 1 : 0 : size <= 24 ? d >= 32 ? 3 : d >= 16 ? 2 : d >= 8 ? 1 : 0 : size <= 32 ? d >= 32 ? 3 : d >= 4 ? 2 : 1 : 3
    }

    // MARK: - From other pictures

    /// The blocks around one that are mixed with it: which one, where it begins, how far it reaches, and whether it is at the left.
    private mutating func neighbors(_ r: borrowing AV1Reader, _ b: AV1Block) -> (InlineArray<8, SIMD4<Int>>, Int) {
        var all = InlineArray<8, SIMD4<Int>>(repeating: .zero), n = 0
        for side in 0..<2 where side == 0 ? b.hasUp : b.hasLeft {
            let first = Int(side == 0 ? b.x : b.y), size = side == 0 ? b.wide : b.high, most = n + min(4, Int(side == 0 ? b.logs.x : b.logs.y)), end = min(side == 0 ? across : down, first + size)
            var i = first
            while n < most, i < end {
                let k = Int(r.map[side == 0 ? (Int(b.y) - 1) * across + i | 1 : (i | 1) * across + Int(b.x) - 1]), o = r.blocks[k], step = min(max(side == 0 ? o.wide : o.high, 2), 16)
                if o.from.x > 0 { all[n] = SIMD4(k, i, step, side); n += 1 }
                i += step
            }
        }
        return (all, n)
    }
    /// The first band of another picture that a block needs and that isn't there yet.
    private mutating func missing(_ j: AV1Job, _ r: borrowing AV1Reader, _ b: AV1Block) -> (Frame, Int)? {
        let bottom = (Int(b.y) + b.high) * 4
        func look(_ o: AV1Block, _ k: Int, _ last: Int?) -> (Frame, Int)? {
            let f = j.others[Int(o.from[k]) - 1], l = f.layout
            let band = isScaled >> UInt8(o.from[k]) & 1 == 1 ? l.count - 1 : l.band(last ?? bottom + Int(o.motion[2 * k]) >> 3 + 10)
            return band >= f.count ? (f, band) : nil
        }
        for k in 0..<2 where b.from[k] > 0 {
            var last: Int?
            if let (g, _) = bend(j, r, b, k) {
                // The lowest one is at one of the corners.
                func y(_ dx: Int, _ dy: Int) -> Int { (Int(g.v[4]) * (Int(b.x) * 4 + dx) + Int(g.v[5]) * (Int(b.y) * 4 + dy) + Int(g.v[1])) >> 16 }
                last = max(max(y(0, 0), y(b.wide * 4, 0)), max(y(0, b.high * 4), y(b.wide * 4, b.high * 4))) + 18
            }
            if let m = look(b, k, last) { return m }
        }
        if b.mixes { let (all, n) = neighbors(r, b); for i in 0..<n { if let m = look(r.blocks[all[i].x], 0, nil) { return m } } }
        if b.hasColor, b.logs.x == 0 || b.logs.y == 0 {
            for i in 1..<4 where (i & 1 == 0 || b.logs.x == 0) && (i < 2 || b.logs.y == 0) {
                let o = r.blocks[Int(r.map[(Int(b.y) - i >> 1) * across + Int(b.x) - i & 1])]
                if o.from.x > 0, let m = look(o, 0, nil) { return m }
            }
        }
        return nil
    }
    /// How a block is bent, if it is.
    private mutating func bend(_ j: AV1Job, _ r: borrowing AV1Reader, _ b: AV1Block, _ k: Int) -> (Bend, SIMD4<Int32>)? {
        if b.logs.x == 0 || b.logs.y == 0 { return nil }
        if b.bend >= 0 { let g = r.bends[Int(b.bend)]; return g.slants.map { (g, $0) } }
        if b.isGlobal, let s = slants[Int(b.from[k])] { return (j.look.bend[Int(b.from[k])], s) }
        return nil
    }

    /// Takes a plane of a block from other pictures, or from another place in this one.
    private mutating func move(_ j: AV1Job, _ r: borrowing AV1Reader, _ b: AV1Block, _ p: Int) {
        let half = p > 0 ? 1 : 0, x = Int(b.x) >> half * 4, y = Int(b.y) >> half * 4, w = max(b.wide * 4 >> half, 4), h = max(b.high * 4 >> half, 4), to = starts[p] + y * strides[p] + x
        if p > 0, !b.isCopy, b.logs.x == 0 || b.logs.y == 0 {
            // Colours of small blocks come from as many places as there are blocks, if all have moved.
            let dx = b.logs.x == 0 ? 1 : 0, dy = b.logs.y == 0 ? 1 : 0
            func other(_ x: Int, _ y: Int) -> AV1Block { r.blocks[Int(r.map[(Int(b.y) - y) * across + Int(b.x) - x])] }
            var all = true
            for i in 0...dy { for k in 0...dx where other(k, i).from.x <= 0 { all = false } }
            if all {
                for i in 0...dy { for k in 0...dx { fetch(j, other(dx - k, dy - i), 0, p, x + 2 * k, y + 2 * i, dx == 1 ? 2 : w, dy == 1 ? 2 : h, .here, starts[p] + (y + 2 * i) * strides[p] + x + 2 * k) } }
                return
            }
        }
        if b.isCopy { copy(b, p, x, y, w, h, to); return }
        // What is outside of the picture isn't needed.
        let seen = SIMD2(min(w, (across * 4 >> half - x + 7) & ~7), min(h, down * 4 >> half - y)), isBoth = b.from.y > 0
        for k in 0..<(isBoth ? 2 : 1) {
            let place: Place = isBoth ? k == 0 ? .first : .second : b.fill > 0 ? .first : .here, at = place == .here ? to : 0
            if w >= 8, h >= 8, let (g, s) = bend(j, r, b, k) { bend(j, b, k, p, g, s, x, y, seen.x, seen.y, place, at, isMixed: isBoth) } else { fetch(j, b, k, p, x, y, seen.x, seen.y, of: h, place, at, isMixed: isBoth) }
        }
        if b.fill > 0 { fillToo(j, r, b, p, x, y, w, h, to) }
        if isBoth { mix(j, b, p, seen.x, seen.y, to) }
        if b.mixes { blend(j, r, b, p, w, h) }
    }
    private enum Place { case here, first, second }

    /// Takes a rectangle from another picture.
    /// - Parameters:
    ///   - b: The block that says from where.
    ///   - whole: How high all of it is, if only a part is seen.
    ///   - isMixed: Whether it needs more bits, since there is another one.
    private mutating func fetch(_ j: AV1Job, _ b: AV1Block, _ k: Int, _ p: Int, _ x: Int, _ y: Int, _ w: Int, _ h: Int, of whole: Int? = nil, _ place: Place, _ to: Int, isMixed: Bool = false) {
        let half = p > 0 ? 1 : 0, from = Int(b.from[k]) - 1, f = j.others[from], step = strides[p], high = 16 >> half
        // Small blocks have filters that don't look as far.
        let small: InlineArray<4, Int> = [4, 5, 4, 3], down = (whole ?? h <= 4 ? small[Int(b.filters.x)] : Int(b.filters.x)) * 16, across = (w <= 4 ? small[Int(b.filters.y)] : Int(b.filters.y)) * 16
        if isScaled >> UInt8(from + 1) & 1 == 1 { scaled(j, f, b, k, p, x, y, w, h, across, down, place, to, isMixed); return }
        let m = SIMD2(Int(b.motion[2 * k + 1]), Int(b.motion[2 * k])) &* (2 >> half), tx = m.x & 15 == 0 ? nil : taps[across + m.x & 15], ty = m.y & 15 == 0 ? nil : taps[down + m.y & 15]
        let bottom = (layout.height + half) >> half, stride = place == .here ? step : 128
        // No more at once than fits into what is around the picture, of which colours have half as much.
        for cx in Swift.stride(from: 0, to: w, by: 64 >> half) {
            let cw = min(w - cx, 64 >> half)
            // Farther outside than this, all pixels are the same.
            let sx = min(max(x &+ cx &+ m.x &>> 4, -cw &- 5), (layout.width &+ half) &>> half &+ 3)
            var r = 0
            while r < h {
                // As many rows as have all that they need in one band. Far above the picture those are few, and otherwise at least as many.
                let first = y &+ r &+ m.y &>> 4, sy = min(max(first, 0 &- high &- 4), bottom &+ 3), n0 = min(h &- r, high), band = layout.band((sy &+ n0 &+ 3) &<< half)
                let end = band == layout.count &- 1 ? bottom &+ layout.room &>> half : (band &+ 1) &* (layout.high &>> half), n = first != sy ? n0 : min(h &- r, max(end &- 4 &- sy, n0)), i = from &* layout.count &+ band
                if bands[i].isEmpty { bands[i] = f.band(band).wide }
                let all = bands[i], at = layout.start(p, band) &+ sy &* step &+ sx, o = to &+ r &* stride &+ cx
                switch place {
                case .here: var s = pixels.mutableSpan, d = s.mutableBytes; AV1Pixels.fetch(all.span.bytes, at, step, tx, ty, cw, n, bits, isMixed: isMixed, &d, o, stride)
                case .first: var s = self.first.mutableSpan, d = s.mutableBytes; AV1Pixels.fetch(all.span.bytes, at, step, tx, ty, cw, n, bits, isMixed: isMixed, &d, o, stride)
                case .second: var s = second.mutableSpan, d = s.mutableBytes; AV1Pixels.fetch(all.span.bytes, at, step, tx, ty, cw, n, bits, isMixed: isMixed, &d, o, stride)
                }
                r &+= n
            }
        }
    }
    /// The same from a picture of another size.
    private mutating func scaled(_ j: AV1Job, _ f: Frame, _ b: AV1Block, _ k: Int, _ p: Int, _ x: Int, _ y: Int, _ w: Int, _ h: Int, _ across: Int, _ down: Int, _ place: Place, _ to: Int, _ isMixed: Bool) {
        let half = p > 0 ? 1 : 0, l = f.layout, own = SIMD2(j.look.width, j.look.height), other = SIMD2(l.width, l.height), stride = place == .here ? strides[p] : 128
        func one(_ i: Int, _ at: Int, _ m: Int16) -> (Int, Int) {
            let scale = (other[i] << 14 + own[i] / 2) / own[i], base = (at << 4 + (2 * Int(m)) >> half + 8) * scale - 8 << 14
            return (Bend.rounded(base, 8) + 32, Bend.rounded(scale, 4))
        }
        let (sx, dx) = one(0, x, b.motion[2 * k + 1]), (sy, dy) = one(1, y, b.motion[2 * k]), last = SIMD2((l.width + half) >> half - 1, (l.height + half) >> half - 1)
        // Pieces of 64 pixels, since more is needed of a larger picture.
        for cx in Swift.stride(from: 0, to: w, by: 64) {
            let cw = min(w - cx, 64), start = sx + dx * cx, first = start >> 10 - 3, count = min((dx * cw) >> 10 + 9, 144)
            let line = { (y: Int, out: inout InlineArray<144, Int16>) in
                let (band, i) = f.row(p, min(max(y, 0), last.y)), all = band.wide
                for c in 0..<count { out[c] = Int16(truncatingIfNeeded: all[i &+ min(max(first &+ c, 0), last.x)]) }
            }
            switch place {
            case .here: var s = pixels.mutableSpan, d = s.mutableBytes; AV1Pixels.fetch(line, SIMD2(start, sy), SIMD2(dx, dy), across, down, taps.span, cw, h, bits, isMixed: isMixed, &room, &d, to + cx, stride)
            case .first: var s = self.first.mutableSpan, d = s.mutableBytes; AV1Pixels.fetch(line, SIMD2(start, sy), SIMD2(dx, dy), across, down, taps.span, cw, h, bits, isMixed: isMixed, &room, &d, to + cx, stride)
            case .second: var s = second.mutableSpan, d = s.mutableBytes; AV1Pixels.fetch(line, SIMD2(start, sy), SIMD2(dx, dy), across, down, taps.span, cw, h, bits, isMixed: isMixed, &room, &d, to + cx, stride)
            }
        }
    }
    /// Takes a rectangle that is turned or bent, eight by eight pixels at a time.
    private mutating func bend(_ j: AV1Job, _ b: AV1Block, _ k: Int, _ p: Int, _ g: Bend, _ slants: SIMD4<Int32>, _ x: Int, _ y: Int, _ w: Int, _ h: Int, _ place: Place, _ to: Int, isMixed: Bool) {
        let half = p > 0 ? 1 : 0, from = Int(b.from[k]) - 1, f = j.others[from], step = strides[p], stride = place == .here ? step : 128, last = SIMD2((layout.width + half) >> half - 1, (layout.height + half) >> half - 1)
        for cy in Swift.stride(from: 0, to: h, by: 8) { for cx in Swift.stride(from: 0, to: w, by: 8) {
            let sx = (x + cx + 4) << half, sy = (y + cy + 4) << half
            let dx = (Int(g.v[2]) * sx + Int(g.v[3]) * sy + Int(g.v[0])) >> half, dy = (Int(g.v[4]) * sx + Int(g.v[5]) * sy + Int(g.v[1])) >> half
            let px = min(max(dx >> 16, -8), last.x + 8), py = min(max(dy >> 16, -8), last.y + 8), band = layout.band((py + 7) << half), i = from * layout.count + band
            if bands[i].isEmpty { bands[i] = f.band(band).wide }
            let all = bands[i], at = layout.start(p, band) + py * step + px, o = to + cy * stride + cx, fine = SIMD2(Int32(dx & 65535), Int32(dy & 65535))
            switch place {
            case .here: var s = pixels.mutableSpan, d = s.mutableBytes; AV1Pixels.bend(all.span.bytes, at, step, fine, slants, bends.span, bits, isMixed: isMixed, &d, o, stride)
            case .first: var s = self.first.mutableSpan, d = s.mutableBytes; AV1Pixels.bend(all.span.bytes, at, step, fine, slants, bends.span, bits, isMixed: isMixed, &d, o, stride)
            case .second: var s = second.mutableSpan, d = s.mutableBytes; AV1Pixels.bend(all.span.bytes, at, step, fine, slants, bends.span, bits, isMixed: isMixed, &d, o, stride)
            }
        } }
    }
    /// Takes a rectangle from another place in the same picture.
    private mutating func copy(_ b: AV1Block, _ p: Int, _ x: Int, _ y: Int, _ w: Int, _ h: Int, _ to: Int) {
        let half = p > 0 ? 1 : 0, m = SIMD2(Int(b.motion.y), Int(b.motion.x)) &* (2 >> half), sx = x + m.x >> 4, sy = y + m.y >> 4, last = SIMD2(across * 4 >> half - 1, down * 4 >> half - 1), step = 144, stride = strides[p]
        for r in 0..<h + 1 { for c in 0..<w + 1 { room[r &* step &+ c] = Int16(truncatingIfNeeded: pixels[starts[p] &+ min(max(sy &+ r, 0), last.y) &* stride &+ min(max(sx &+ c, 0), last.x)]) } }
        // Only halves are left, and only of colours.
        let fx = m.x & 15 != 0 ? 1 : 0, fy = m.y & 15 != 0 ? 1 : 0
        for r in 0..<h { for c in 0..<w {
            let i = r &* step &+ c, v = Int(room[i]) &+ Int(room[i &+ fx]) &+ Int(room[i &+ fy &* step]) &+ Int(room[i &+ fy &* step &+ fx])
            pixels[to &+ r &* stride &+ c] = UInt16(truncatingIfNeeded: (v &+ 2) &>> 2)
        } }
    }

    // MARK: - Two become one

    private mutating func mix(_ j: AV1Job, _ b: AV1Block, _ p: Int, _ w: Int, _ h: Int, _ to: Int) {
        let isHalf = p > 0
        if b.mix == .difference, p == 0 { var s = mask.mutableSpan, d = s.mutableBytes; AV1Pixels.difference(first.span.bytes, second.span.bytes, 128, w, h, bits, isOther: b.isOther, &d) }
        if b.mix == .wedge, wedges == nil { wedges = AV1Wedges() }
        var s = pixels.mutableSpan, d = s.mutableBytes
        switch b.mix {
        case .distance: AV1Pixels.mix(first.span.bytes, second.span.bytes, Self.weight(j, b), 128, w, h, bits, &d, to, strides[p])
        case .difference: AV1Pixels.mix(first.span.bytes, second.span.bytes, mask.span.bytes, 0, 128, isHalf: isHalf, 128, w, h, bits, &d, to, strides[p])
        case .wedge: AV1Pixels.mix(first.span.bytes, second.span.bytes, wedges!.all.span.bytes, wedges!.start(b), b.wide * 4, isHalf: isHalf, 128, w, h, bits, &d, to, strides[p])
        default: AV1Pixels.mix(first.span.bytes, second.span.bytes, 128, w, h, bits, &d, to, strides[p])
        }
    }
    /// How much the first of two counts, of 16: more if it is nearer in time.
    private static func weight(_ j: AV1Job, _ b: AV1Block) -> Int32 {
        func away(_ k: Int) -> Int { min(abs(j.film.distance(Int(j.look.orders[Int(b.from[k])]), j.look.order)), 31) }
        let d0 = away(1), d1 = away(0), isNear = d0 <= d1, weights: InlineArray<3, Int> = [3, 5, 7], all: InlineArray<4, SIMD2<Int32>> = [SIMD2(9, 7), SIMD2(11, 5), SIMD2(12, 4), SIMD2(13, 3)]
        var i = 3
        if d0 > 0, d1 > 0 {
            i = 0
            while i < 3 {
                let c0 = isNear ? weights[i] : 2, c1 = isNear ? 2 : weights[i]
                if isNear ? d0 * c0 > d1 * c1 : d0 * c0 < d1 * c1 { break }
                i += 1
            }
        }
        return isNear ? all[i].y : all[i].x
    }
    /// Fills a block too, and mixes that with what came from another picture.
    private mutating func fillToo(_ j: AV1Job, _ r: borrowing AV1Reader, _ b: AV1Block, _ p: Int, _ x: Int, _ y: Int, _ w: Int, _ h: Int, _ to: Int) {
        let mode = ([0, 1, 2, 9] as InlineArray<4, Int>)[Int(b.fill) - 1]
        fill(j, r, b, p, mode, 0, x >> 2, y >> 2, w, h, hasUp: p > 0 ? b.hasColorUp : b.hasUp, hasLeft: p > 0 ? b.hasColorLeft : b.hasLeft)
        if b.mix == .wedge, wedges == nil { wedges = AV1Wedges() }
        var s = pixels.mutableSpan, d = s.mutableBytes
        if b.mix == .wedge { AV1Pixels.blend(first.span.bytes, wedges!.all.span.bytes, wedges!.start(b), b.wide * 4, isHalf: p > 0, 128, w, h, &d, to, strides[p]); return }
        let scale = 128 / max(w, h)
        var line = InlineArray<40, Int16>(repeating: 0)
        for i in 0..<max(w, h) { line[i] = Int16(AV1Tables.fillWeights[i * scale]) }
        AV1Pixels.blend(first.span.bytes, 128, w, h, &d, to, strides[p]) { [line] r, c in
            switch mode { case 0: AV1Pixels.S(repeating: 32); case 1: AV1Pixels.S(repeating: line[r]); case 2: AV1Pixels.load(line.span.bytes, c); default: AV1Pixels.larger(AV1Pixels.S(repeating: line[r]), AV1Pixels.load(line.span.bytes, c)) }
        }
    }
    /// Mixes the edges of a block with what they would be if they had moved like the blocks next to them.
    private mutating func blend(_ j: AV1Job, _ r: borrowing AV1Reader, _ b: AV1Block, _ p: Int, _ w: Int, _ h: Int) {
        let half = p > 0 ? 1 : 0, (all, n) = neighbors(r, b), stride = strides[p]
        for i in 0..<n {
            let o = r.blocks[all[i].x], isLeft = all[i].w == 1, reach = all[i].z * 4 >> half
            if !isLeft, w * h < 64 { continue }
            let pw = isLeft ? min(w >> 1, 32 >> half) : min(w, reach), ph = isLeft ? min(h, reach) : min(h >> 1, 32 >> half)
            let x = (isLeft ? Int(b.x) : all[i].y) * 4 >> half, y = (isLeft ? all[i].y : Int(b.y)) * 4 >> half, to = starts[p] + y * stride + x
            fetch(j, o, 0, p, x, y, pw, ph, .first, 0)
            var s = pixels.mutableSpan, d = s.mutableBytes
            let k = (isLeft ? pw : ph) - 2
            AV1Pixels.blend(first.span.bytes, 128, pw, ph, &d, to, stride) { [edges] r, c in
                isLeft ? AV1Pixels.S(edges.span.bytes.load(fromByteOffset: k &+ c, as: SIMD8<UInt8>.self)) : AV1Pixels.S(repeating: Int16(edges[k &+ r]))
            }
        }
    }
}

/// Which part of a block comes from which picture, if a line divides it.
struct AV1Wedges {
    /// All masks: for each size those of 16 lines, and then the same the other way round.
    private(set) var all: [UInt8] = []
    private var starts = InlineArray<22, Int>(repeating: 0)

    func start(_ b: AV1Block) -> Int { starts[Int(b.size)] + ((b.isOther ? 16 : 0) + Int(b.wedge)) * b.wide * b.high * 16 }

    init() {
        // How one row or column changes at the line.
        let odd: InlineArray<8, UInt8> = [1, 2, 6, 18, 37, 53, 60, 63], even: InlineArray<8, UInt8> = [1, 4, 11, 27, 46, 58, 62, 63], straight: InlineArray<8, UInt8> = [0, 2, 7, 21, 43, 57, 62, 64]
        func at(_ e: InlineArray<8, UInt8>, _ i: Int) -> Int { i < 28 ? 0 : i > 35 ? 64 : Int(e[i - 28]) }
        /// How much there is of the first at a place, of 64 by 64: along a line that lies, that stands, or one of four slants.
        func master(_ way: Int, _ y: Int, _ x: Int) -> Int {
            func steep(_ y: Int, _ x: Int) -> Int { let k = min(max(x - 16 + y >> 1 + y & 1, 0), 63); return at(y & 1 == 1 ? odd : even, k) }
            switch way {
            case 0: return at(straight, y)
            case 1: return at(straight, x)
            case 2: return steep(x, y)
            case 3: return steep(y, x)
            case 4: return 64 - steep(y, 63 - x)
            default: return 64 - steep(x, 63 - y)
            }
        }
        /// Which line, and where it goes through, in eighths of the block: for high blocks, wide ones, and squares.
        let common: InlineArray<8, SIMD3<Int>> = [SIMD3(2, 4, 2), SIMD3(2, 4, 6), SIMD3(5, 4, 2), SIMD3(5, 4, 6), SIMD3(3, 2, 4), SIMD3(3, 6, 4), SIMD3(4, 2, 4), SIMD3(4, 6, 4)]
        let own: InlineArray<12, SIMD3<Int>> = [
            SIMD3(0, 4, 2), SIMD3(0, 4, 4), SIMD3(0, 4, 6), SIMD3(1, 4, 4), SIMD3(1, 2, 4), SIMD3(1, 4, 4), SIMD3(1, 6, 4), SIMD3(0, 4, 4), SIMD3(0, 4, 2), SIMD3(0, 4, 6), SIMD3(1, 2, 4), SIMD3(1, 6, 4),
        ]
        let sizes: InlineArray<9, SIMD3<Int>> = [SIMD3(3, 8, 8), SIMD3(4, 8, 16), SIMD3(5, 16, 8), SIMD3(6, 16, 16), SIMD3(7, 16, 32), SIMD3(8, 32, 16), SIMD3(9, 32, 32), SIMD3(18, 8, 32), SIMD3(19, 32, 8)]
        for s in 0..<9 {
            let w = sizes[s].y, h = sizes[s].z, shape = h > w ? 0 : h < w ? 1 : 2, first = all.count
            starts[sizes[s].x] = first
            all += [UInt8](repeating: 0, count: 32 * w * h)
            for i in 0..<16 {
                let c = i < 4 ? SIMD3(i + 2, 4, 4) : i < 8 ? own[shape * 4 + i - 4] : common[i - 8], x0 = 32 - (c.y * w) >> 3, y0 = 32 - (c.z * h) >> 3
                var sum = 0
                for x in 0..<w { sum += master(c.x, y0, x0 + x) }
                for y in 1..<h { sum += master(c.x, y0 + y, x0) }
                let isOther = (sum + (w + h - 1) / 2) / (w + h - 1) < 32
                for y in 0..<h { for x in 0..<w {
                    let v = master(c.x, y0 + y, x0 + x), k = i * w * h + y * w + x
                    all[first + k + (isOther ? 16 * w * h : 0)] = UInt8(v); all[first + k + (isOther ? 0 : 16 * w * h)] = UInt8(64 - v)
                } }
            }
        }
        // Several weights are always read at once.
        all += [UInt8](repeating: 0, count: 64)
    }
}
