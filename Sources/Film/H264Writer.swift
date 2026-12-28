// Film/H264Writer.swift
// Writes pictures as ITU-T H.264 has them. What is guessed, added and smoothed is done by `H264Blocks`, so whoever reads the film sees the same.

import MediaBits
import SIMDKit

/// What a film and its pictures say about themselves.
struct H264Heads: Sendable {
    /// Both units, without what says where they begin.
    let film: [UInt8], look: [UInt8]
    let filmRead: H264Film, lookRead: H264Look

    /// - Parameter rate: How many pictures are shown in how many units of time.
    init(width: Int, height: Int, rate: (count: Int, units: Int), colors: PictureColors) throws(MediaError) {
        let wide = (width + 15) / 16, high = (height + 15) / 16, perSecond = wide * high * rate.count / max(rate.units, 1)
        let level = [(30, 1620, 40500), (31, 3600, 108_000), (40, 8192, 245_760), (42, 8704, 522_240), (51, 36864, 983_040), (52, 36864, 2_073_600), (60, 139_264, 4_177_920)].first { wide * high <= $0.1 && perSecond <= $0.2 }?.0 ?? 62
        var b = BitWriter()
        // High profile, in which nothing is shown in two halves.
        b.put(100, 8); b.put(0, 8); b.put(level, 8); b.number(0)
        b.number(1); b.number(0); b.number(0); b.put(false); b.put(false)
        // Eight bits for the number of a picture, and for when it is shown. Others are made from the last four at most.
        b.number(4); b.number(0); b.number(4); b.number(4); b.put(false)
        b.number(wide - 1); b.number(high - 1); b.put(true); b.put(true)
        let right = wide * 16 - width, below = high * 16 - height
        b.put(right + below > 0)
        if right + below > 0 { b.number(0); b.number(right / 2); b.number(0); b.number(below / 2) }
        b.put(true); b.put(false); b.put(false)
        b.put(true); b.put(5, 3); b.put(colors.isFull); b.put(true); b.put(colors.primaries, 8); b.put(colors.transfer, 8); b.put(colors.matrix, 8)
        b.put(false)
        // Half as many as there are, since each could have two halves.
        b.put(true); b.put(rate.units, 32); b.put(rate.count * 2, 32); b.put(true)
        b.put(false); b.put(false); b.put(false)
        // Up to three come before one that is shown earlier.
        b.put(true); b.put(true); b.number(0); b.number(0); b.number(11); b.number(11); b.number(3); b.number(4)
        b.put(true); b.align()
        var l = BitWriter()
        l.number(0); l.number(0); l.put(true); l.put(false); l.number(0); l.number(0); l.number(0); l.put(false); l.put(0, 2)
        l.signedNumber(0); l.signedNumber(0); l.signedNumber(0); l.put(true); l.put(false); l.put(false)
        l.put(true); l.put(false); l.signedNumber(0)
        l.put(true); l.align()
        filmRead = try H264Film(b.bytes); lookRead = try H264Look(l.bytes, [filmRead])
        film = Unit.bytes(head: 0x67, b.bytes); look = Unit.bytes(head: 0x68, l.bytes)
    }
    /// What a decoder has to know first, as MP4 files keep it.
    var configuration: [UInt8] {
        [1, film[1], film[2], film[3], 0xFF, 0xE1, UInt8(film.count >> 8), UInt8(film.count & 255)] + film + [1, UInt8(look.count >> 8), UInt8(look.count & 255)] + look + [0xFD, 0xF8, 0xF8, 0]
    }
}

/// What a picture is made from, and what it is for.
struct H264Order: Sendable {
    /// The pictures that are shown before and after it. One with neither stands for itself.
    var before: Frame?, after: Frame?
    /// How the motion of `before`, or of `after` if there is one, goes on to here from each of them, in 256ths.
    var pace = SIMD2<Int>.zero
    /// How each block of 32 by 32 pixels has moved since both, as far as that is known, and how many rows farther down something can come from.
    var ways: [[SIMD2<Int16>]] = [[], []], reach = 60
    /// How much finer each block of 32 by 32 pixels is than usual, as more is made from it.
    var worth: [Double] = []
    /// Whether others are made from it.
    var isReference = true
    /// How many such came since the last picture that stands for itself, when it is shown after that, and how many of those there were.
    var number = 0, shown = 0, keyNumber = 0
    /// How many such pictures ago `before` was, unless it was the last one, and which ones aren't needed any more.
    var way: Int?, dropped: [Int] = []
}

/// Makes one picture after the other smaller.
struct H264Writer: ~Copyable {
    typealias W = Blocks.W
    typealias B = Blocks.B
    typealias V = SIMD2<Int16>

    private let heads: H264Heads, wide: Int, high: Int, layout: PictureLayout
    private var blocks: H264Blocks<UInt8>, out = ArithmeticWriter(Arithmetic([]))
    /// How much coarser or finer each block is than the rest of its picture.
    private var finer: [Int]

    // The block that is written: its pixels, those of both colours side by side, and what is guessed.
    private var bright = Rows(repeating: .zero), colors = Rows(repeating: .zero), guess = Rows(repeating: .zero)
    /// What is left of it, in the order in which it is written: 16 blocks of brightness, four for each colour, then the means of all those.
    private var levels = InlineArray<27, W>(repeating: .zero), filled = InlineArray<27, UInt16>(repeating: 0)
    private var intra = Steps(26, isIntra: true), inter = Steps(26, isIntra: false), colorIntra = Steps(26, isIntra: true), colorInter = Steps(26, isIntra: false)
    private var scale = 26, isWhole = true, hasEights = false
    /// Where each number of 8 by 8 is in the order in which they are written.
    private let order8: InlineArray<64, UInt8>
    /// How much the pixels can differ for a bit less, in 16ths.
    private var price = 0
    /// How the motion of another picture goes on.
    private var pace = SIMD2<Int>.zero, ways: [[V]] = [[], []], reach = 0

    init(_ h: H264Heads) {
        heads = h; wide = h.filmRead.wide; high = h.filmRead.high; layout = h.filmRead.layout; blocks = H264Blocks(h.filmRead)
        finer = [Int](repeating: 0, count: wide * high)
        var o = InlineArray<64, UInt8>(repeating: 0)
        for i in 0..<64 { o[Int(H264Matrices.zigzag8[i])] = UInt8(i) }
        order8 = o
    }

    // MARK: - A picture

    /// How far motion can go. The rows of other pictures have to be there as far as it goes down.
    private static let farthest = 240

    /// Writes a picture, and shows in `frame` what whoever reads it will see, as far as it is done. So the next one can be begun meanwhile.
    /// - Parameter done: Is given the only unit that the picture has, before the last rows are shown.
    mutating func write(_ p: borrowing FilmNumbers, scale s: Int, _ order: H264Order, into frame: Frame, _ done: ([UInt8]) -> Void) async {
        isWhole = order.before == nil; pace = order.pace; ways = order.ways; reach = order.reach
        let name = Self.name(order), head = head(order, s)
        begin(head, name, order, frame)
        scale = s
        measure(p, order.worth)
        for y in 0..<high {
            let k = layout.band(y * 16 + 16 + reach + 3)
            if let f = order.before { await f.wait(for: k) }
            if let f = order.after { await f.wait(for: k) }
            for _ in 0..<wide {
                block(p)
                out.end(blocks.at == wide * high - 1)
                _ = blocks.advance()
            }
            if order.isReference, blocks.settle(row: y) { await frame.ring() }
        }
        done(Unit.bytes(head: name, head + out.bytes))
        if order.isReference { blocks.finish() } else { blocks.leave() }
        await frame.ring()
    }
    private static func name(_ o: H264Order) -> UInt8 { o.before == nil ? 0x65 : o.isReference ? 0x61 : 0x01 }
    /// What a picture says about itself.
    private func head(_ o: H264Order, _ s: Int) -> [UInt8] {
        var h = BitWriter()
        h.number(0); h.number(isWhole ? 7 : o.after == nil ? 5 : 6); h.number(0); h.put(o.number & 255, 8)
        if isWhole { h.number(o.keyNumber & 1) }
        h.put(o.shown * 2 & 255, 8)
        if o.after != nil {
            // Motion that isn't said is like what is around, and both lists begin with the nearest picture.
            h.put(true); h.put(0, 3)
        } else if !isWhole {
            h.put(false); h.put(o.way != nil)
            if let w = o.way { h.number(0); h.number(w - 1); h.number(3) }
        }
        if isWhole { h.put(0, 2) } else if o.isReference {
            h.put(!o.dropped.isEmpty)
            if !o.dropped.isEmpty { for d in o.dropped { h.number(1); h.number(d - 1) }; h.number(0) }
        }
        if !isWhole { h.number(0) }
        h.signedNumber(s - heads.lookRead.scale); h.number(0); h.signedNumber(0); h.signedNumber(0)
        h.align(with: 1)
        return h.bytes
    }
    /// Begins as one who reads it does.
    private mutating func begin(_ head: [UInt8], _ name: UInt8, _ order: H264Order, _ frame: Frame) {
        let unit = Unit(Unit.bytes(head: name, head).span.bytes, skip: 1)
        var bits = FilmBits(unit.data)
        guard let part = try? H264Part(&bits, unit.head, [heads.filmRead], [heads.lookRead]) else { preconditionFailure("What is written can be read") }
        blocks.begin(frame, isReference: order.isReference)
        blocks.begin(H264Slice(unit: unit, position: bits.position, part: part, look: heads.lookRead, lists: [order.before, order.after].map { $0.map { [Reference(frame: $0, isLong: false)] } ?? [] }), orders: .zero)
        out = ArithmeticWriter(blocks.reader)
    }
    /// Errors are seen first where little happens. Such places get finer steps, and busy ones coarser ones.
    private mutating func measure(_ p: borrowing FilmNumbers, _ worth: [Double]) {
        let d = p.y.span.bytes, one = B(repeating: 1), row = wide * 16
        var sum = 0.0, all = [Double](repeating: 0, count: finer.count)
        for b in finer.indices {
            var s = SIMD4<UInt32>.zero, q = SIMD4<UInt32>.zero
            for r in 0..<16 { let v = Blocks.load(d, (b / wide &* 16 &+ r) &* row &+ b % wide &* 16); s = s.adding(products: v, one); q = q.adding(products: v, v) }
            let t = Int(s.wrappedSum())
            all[b] = Maths.log2(Double(Int(q.wrappedSum()) - t * t >> 8 + 64)); sum += all[b]
        }
        let mean = sum / Double(max(finer.count, 1))
        for b in finer.indices { finer[b] = Int(min(max(all[b] - mean, -10), 10).rounded() - (worth.isEmpty ? 0 : worth[b / wide / 2 * ((wide + 1) / 2) + b % wide / 2].rounded())) }
    }

    // MARK: - A block

    private mutating func take(_ p: borrowing FilmNumbers) {
        let y = p.y.span.bytes, u = p.u.span.bytes, v = p.v.span.bytes, row = wide * 16, at = blocks.y * 16 * row + blocks.x * 16, half = blocks.y * 8 * (row / 2) + blocks.x * 8
        for r in 0..<16 { bright[r] = Blocks.load(y, at &+ r &* row) }
        for r in 0..<8 { colors[r] = B(lowHalf: u.load(fromByteOffset: half &+ r &* row / 2, as: SIMD8<UInt8>.self), highHalf: v.load(fromByteOffset: half &+ r &* row / 2, as: SIMD8<UInt8>.self)) }
        let s = min(max(scale + finer[blocks.at], 1), 51)
        if inter.scale != s || price == 0 {
            let c = Int(H264Tables.colorScale[s])
            intra = Steps(s, isIntra: true); inter = Steps(s, isIntra: false); colorIntra = Steps(c, isIntra: true); colorInter = Steps(c, isIntra: false)
            price = max(Int(Maths.exp2(Double(s) / 6 - 2) * 16), 8)
        }
    }
    private mutating func block(_ p: borrowing FilmNumbers) {
        blocks.begin()
        take(p)
        let at = blocks.at
        if isWhole { alone(limit: .max); return }
        // Most blocks are where they are expected to be.
        blocks.skip(); blocks.move()
        let usual = blocks.v[cell(0, 0)]
        if fit(isFinal: false) == 0 { skip(true); blocks.lastChange = 0; return }
        if blocks.isTwo { between(); return }
        blocks.beginMotion(); blocks.flags[at] = 0
        for i in 0..<16 { blocks.change[cell(i & 3, i >> 2)] = .zero }
        let found = search(usual)
        if found.cost > 24 * price, alone(limit: found.cost) { return }
        blocks.kinds[at] = .moved
        blocks.fill(0, 0, 0, 4, 4, found.motion[0], 0)
        if found.shape != 0 { for q in 1..<4 { blocks.fill(0, (q & 1) * 2, q & 2, 2, 2, found.motion[q], 0) } } else { blocks.flags[at] = 16 }
        blocks.move()
        let parts = fit(isFinal: true)
        if parts == 0, found.shape == 0, found.motion[0] == usual {
            blocks.begin(); blocks.skip()
            skip(true); blocks.lastChange = 0
            return
        }
        skip(false)
        out.bit(14, 0)
        switch found.shape {
        case 0: out.bit(15, 0); out.bit(16, 0); change(0, 0, 0, 4, 4, 0)
        case 1: out.bit(15, 1); out.bit(17, 1); change(0, 0, 0, 4, 2, 1); change(0, 0, 2, 4, 2, 1)
        case 2: out.bit(15, 1); out.bit(17, 0); change(0, 0, 0, 2, 4, 2); change(0, 2, 0, 2, 4, 2)
        default:
            out.bit(15, 0); out.bit(16, 1)
            for _ in 0..<4 { out.bit(21, 1) }
            for q in 0..<4 { change(0, (q & 1) * 2, q & 2, 2, 2, 0) }
        }
        blocks.keepMotion()
        write(parts: parts)
        if parts & 15 != 0 { writeEights() }
        rest(parts, -1)
    }
    /// Says whether numbers are for 8 by 8 pixels.
    private mutating func writeEights() {
        out.bit(399 + (blocks.hasLeft ? Int(blocks.flags[blocks.leftAt] >> 3 & 1) : 0) + (blocks.hasTop ? Int(blocks.flags[blocks.topAt] >> 3 & 1) : 0), hasEights ? 1 : 0)
        if hasEights { blocks.flags[blocks.at] |= 8 }
    }
    private mutating func skip(_ isSkipped: Bool) {
        let c = (blocks.hasLeft && blocks.kinds[blocks.leftAt] != .skipped ? 1 : 0) + (blocks.hasTop && blocks.kinds[blocks.topAt] != .skipped ? 1 : 0)
        out.bit((blocks.isTwo ? 24 : 11) + c, isSkipped ? 1 : 0)
    }

    // MARK: - A block between two pictures

    /// Which of both pictures each quarter of a block comes from: 1 for the earlier one, 2 for the later one, 3 for the mean of both, and 0 if
    /// that isn't said, nor how it moved. `shape` is 0 for one piece, 1 and 2 for two halves, and 3 for quarters.
    private struct Between { var cost = 0, shape = 0, uses = InlineArray<4, Int>(repeating: 0), motion = InlineArray<8, V>(repeating: .zero) }

    /// Writes a block that has more to say than nothing.
    private mutating func between() {
        let at = blocks.at
        let found = searchBetween()
        if found.cost > 24 * price, alone(limit: found.cost) { return }
        // As who reads it finds out.
        blocks.kinds[at] = .moved; blocks.flags[at] = 0
        blocks.beginMotion()
        for i in 0..<16 { blocks.change[cell(i & 3, i >> 2)] = .zero }
        var open = 0
        for q in 0..<4 where found.uses[q] == 0 { open |= 1 << q }
        blocks.directs[at] = UInt8(open)
        if open != 0 { blocks.direct(open) }
        for q in 0..<4 where found.uses[q] != 0 { for l in 0..<2 { let isUsed = found.uses[q] >> l & 1 == 1; blocks.fill(l, (q & 1) * 2, q & 2, 2, 2, isUsed ? found.motion[l * 4 + q] : .zero, isUsed ? 0 : -1) } }
        if open == 0, found.shape == 0 { blocks.flags[at] = 16 }
        blocks.move()
        let parts = fit(isFinal: true)
        if parts == 0, open == 15 {
            blocks.begin(); blocks.skip()
            skip(true); blocks.lastChange = 0
            return
        }
        skip(false)
        writeKind(found, open)
        if open == 15 { blocks.flags[at] |= 32 } else {
            for l in 0..<2 {
                @inline(__always) func isUsed(_ q: Int) -> Bool { found.uses[q] >> l & 1 == 1 }
                switch found.shape {
                case 0: if isUsed(0) { change(l, 0, 0, 4, 4, 0) }
                case 1: for q in [0, 2] where isUsed(q) { change(l, 0, q, 4, 2, 1) }
                case 2: for q in [0, 1] where isUsed(q) { change(l, q * 2, 0, 2, 4, 2) }
                default: for q in 0..<4 where isUsed(q) { change(l, (q & 1) * 2, q & 2, 2, 2, 0) }
                }
            }
        }
        blocks.keepMotion()
        write(parts: parts)
        if parts & 15 != 0 { writeEights() }
        rest(parts, -1)
    }
    /// Says how a block is cut, and where its pieces come from.
    private mutating func writeKind(_ b: Between, _ open: Int) {
        writeIsOpen(open == 15)
        if open == 15 { return }
        let first = b.uses[0], second = b.uses[b.shape == 1 ? 2 : 1]
        if b.shape == 0, first < 3 { out.bit(30, 0); out.bit(32, first - 1); return }
        out.bit(30, 1)
        @inline(__always) func put(_ v: Int, _ n: Int) { for k in 0..<n { out.bit(k == 0 ? 31 : 32, v >> (n - 1 - k) & 1) } }
        if b.shape == 0 { put(0, 4) } else if b.shape == 3 {
            put(15, 4)
            for q in 0..<4 {
                let u = b.uses[q]
                out.bit(36, u > 0 ? 1 : 0)
                if u == 0 { continue }
                out.bit(37, u == 3 ? 1 : 0)
                if u < 3 { out.bit(39, u - 1) } else { out.bit(38, 0); out.bit(39, 0); out.bit(39, 0) }
            }
        } else {
            // Which pairs come first follows no rule.
            let pairs: InlineArray<9, Int> = [4, 8, 12, 10, 6, 14, 16, 18, 20], v = pairs[(first - 1) * 3 + second - 1] + b.shape - 1
            if v < 11 { put(v - 3, 4) } else if v == 11 { put(14, 4) } else { put(v + 4, 5) }
        }
    }
    /// Whether nothing is said of where a block comes from.
    private mutating func writeIsOpen(_ isOpen: Bool) {
        @inline(__always) func says(_ has: Bool, _ at: Int) -> Int { has && blocks.kinds[at] != .skipped && blocks.flags[at] & 32 == 0 ? 1 : 0 }
        out.bit(27 + says(blocks.hasLeft, blocks.leftAt) + says(blocks.hasTop, blocks.topAt), isOpen ? 0 : 1)
    }
    /// Finds where a block comes from. What is guessed if nothing is said of that is in the picture.
    private mutating func searchBetween() -> Between {
        let all = B(repeating: 255)
        load(blocks.planes[0], layout.start + blocks.y * 16 * layout.stride + blocks.x * 16, layout.stride)
        var best = Between(cost: Blocks.effort(guess, bright, 16, all) + price >> 4)
        let open = guess
        blocks.beginMotion()
        var target = bright, sides = InlineArray<2, (cost: Int, v: V)>(repeating: (0, .zero)), near = InlineArray<2, InlineArray<8, V>>(repeating: InlineArray(repeating: .zero))
        for l in 0..<2 {
            let k = l << 6
            near[l][1] = blocks.guess(l, 0, 0, 0, 4, 0); near[l][2] = blocks.v[k + cell(-1, 0)]; near[l][3] = blocks.v[k + cell(0, -1)]; near[l][4] = blocks.v[k + cell(4, -1)]; near[l][5] = before(l); near[l][6] = way(l)
            sides[l] = search(l, &target, 0, 0, 4, near[l])
        }
        func attempt(_ cost: Int, _ use: Int, _ a: V, _ b: V, _ best: inout Between) {
            if cost < best.cost { best = Between(cost: cost, shape: 0, uses: InlineArray(repeating: use), motion: InlineArray { $0 < 4 ? a : b }) }
        }
        attempt(sides[0].cost + (3 * price) >> 4, 1, sides[0].v, .zero, &best); attempt(sides[1].cost + (3 * price) >> 4, 2, .zero, sides[1].v, &best)
        let two = both(&target, 0, 0, 4, sides[0].v, sides[1].v)
        attempt(two + (5 * price) >> 4, 3, sides[0].v, sides[1].v, &best)
        guard best.cost > 40 * price else { return best }
        // The same for each quarter.
        var parts = Between(cost: 6 * price >> 4, shape: 3)
        let half = B(lowHalf: SIMD8(repeating: 255), highHalf: .zero)
        for l in 0..<2 { near[l][0] = sides[l].v }
        for q in 0..<4 {
            let i = (q & 1) * 2, j = q & 2
            var still = Rows(repeating: .zero)
            for r in 0..<8 {
                target[r] = B(lowHalf: i == 0 ? bright[j * 4 + r].lowHalf : bright[j * 4 + r].highHalf, highHalf: .zero)
                still[r] = B(lowHalf: i == 0 ? open[j * 4 + r].lowHalf : open[j * 4 + r].highHalf, highHalf: .zero)
            }
            var cost = Blocks.effort(still, target, 8, half) + price >> 4, use = 0, a = V.zero, b = V.zero
            for l in 0..<2 {
                near[l][1] = blocks.v[l << 6 + cell(i - 1, j)]; near[l][2] = blocks.v[l << 6 + cell(i, j - 1)]
                sides[l] = search(l, &target, i, j, 2, near[l])
                let c = sides[l].cost + (3 * price) >> 4
                if c < cost { cost = c; use = l + 1; if l == 0 { a = sides[l].v } else { a = .zero; b = sides[l].v } }
            }
            let two = both(&target, i, j, 2, sides[0].v, sides[1].v), c = two + (5 * price) >> 4
            if c < cost { cost = c; use = 3; a = sides[0].v; b = sides[1].v }
            parts.cost += cost; parts.uses[q] = use; parts.motion[q] = a; parts.motion[4 + q] = b
            if parts.cost >= best.cost { return best }
            for l in 0..<2 { let isUsed = use >> l & 1 == 1; blocks.fill(l, i, j, 2, 2, isUsed ? l == 0 ? a : b : .zero, isUsed ? 0 : -1) }
        }
        @inline(__always) func isSame(_ p: Int, _ q: Int) -> Bool { parts.uses[p] == parts.uses[q] && parts.uses[p] > 0 && parts.motion[p] == parts.motion[q] && parts.motion[4 + p] == parts.motion[4 + q] }
        parts.shape = isSame(0, 1) && isSame(2, 3) ? 1 : isSame(0, 2) && isSame(1, 3) ? 2 : 3
        return parts
    }
    /// What a piece takes that is the mean of both pictures.
    private mutating func both(_ target: inout Rows, _ i: Int, _ j: Int, _ w: Int, _ a: V, _ b: V) -> Int {
        let px = blocks.x * 16 + i * 4, py = blocks.y * 16 + j * 4, size = w * 4, mask = w == 4 ? B(repeating: 255) : B(lowHalf: SIMD8(repeating: 255), highHalf: .zero)
        let usual = (blocks.guess(0, 0, i, j, w, 0), blocks.guess(1, 0, i, j, w, 0)), stride = layout.stride
        var other = Rows(repeating: .zero)
        do { let (k, at) = blocks.place(0, 0, px, py, a, size); Self.fetch(blocks.pixels[k], at, stride, Int(a.x) & 3, Int(a.y) & 3, size, &guess) }
        do { let (k, at) = blocks.place(64, 0, px, py, b, size); Self.fetch(blocks.pixels[k], at, stride, Int(b.x) & 3, Int(b.y) & 3, size, &other) }
        Blocks.mix(&guess, &other, size)
        return Blocks.effort(guess, target, size, mask) + ((bits(a &- usual.0) + bits(b &- usual.1)) * price) >> 4
    }

    // MARK: - Motion

    private struct Found { var cost = 0, shape = 0, motion = InlineArray<4, V>(repeating: .zero) }

    /// How many bits it takes to say how far something is from where it was expected.
    @inline(__always) private func bits(_ v: V) -> Int {
        @inline(__always) func one(_ v: Int16) -> Int { v == 0 ? 1 : 2 &* (16 &- v.magnitude.leadingZeroBitCount) &+ 1 }
        return one(v.x) &+ one(v.y)
    }
    /// Finds where a block came from, in one piece or cut into halves or quarters.
    private mutating func search(_ usual: V) -> Found {
        var near = InlineArray<8, V>(repeating: .zero)
        near[1] = usual; near[2] = blocks.v[cell(-1, 0)]; near[3] = blocks.v[cell(0, -1)]; near[4] = blocks.v[cell(4, -1)]; near[5] = blocks.guess(0, 0, 0, 0, 4, 0)
        near[6] = before(0); near[7] = way(0)
        var target = bright
        let whole = search(0, &target, 0, 0, 4, near)
        var f = Found(cost: whole.cost, shape: 0, motion: InlineArray(repeating: whole.v))
        guard whole.cost > 40 * price else { return f }
        var parts = InlineArray<4, V>(repeating: .zero), cost = 6 * price
        near[0] = whole.v
        for q in 0..<4 {
            let i = (q & 1) * 2, j = q & 2
            for r in 0..<8 { target[r] = B(lowHalf: i == 0 ? bright[j * 4 + r].lowHalf : bright[j * 4 + r].highHalf, highHalf: .zero) }
            near[1] = blocks.v[cell(i - 1, j)]; near[2] = blocks.v[cell(i, j - 1)]
            let one = search(0, &target, i, j, 2, near)
            parts[q] = one.v; cost += one.cost
            if cost >= whole.cost { return f }
            blocks.fill(0, i, j, 2, 2, one.v, 0)
        }
        f.cost = cost; f.motion = parts
        f.shape = parts[0] == parts[1] && parts[2] == parts[3] ? 1 : parts[0] == parts[2] && parts[1] == parts[3] ? 2 : 3
        return f
    }
    /// How a block has moved if things go on as they did in another picture.
    private func before(_ l: Int) -> V {
        let row = wide * 4, k = layout.band(blocks.y * 16), m = blocks.lists[blocks.isTwo ? 1 : 0][0].frame.band(k).motion.vectors[(blocks.y * 4 - k * layout.high / 4) * row + blocks.x * 4]
        return V(Int16(truncatingIfNeeded: (Int(m.x) * pace[l] + 128) >> 8), Int16(truncatingIfNeeded: (Int(m.y) * pace[l] + 128) >> 8))
    }
    /// How it has moved in the smaller pictures that were looked at first.
    private func way(_ l: Int) -> V { ways[l].isEmpty ? .zero : ways[l][blocks.y / 2 * ((wide + 1) / 2) + blocks.x / 2] &<< 2 }
    /// The same for one piece: first by whole pixels, then by halves and quarters.
    /// - Parameters:
    ///   - l: Which picture is searched: 0 for the earlier one, 1 for the later one.
    ///   - near: Where it could have come from.
    private mutating func search(_ l: Int, _ target: inout Rows, _ i: Int, _ j: Int, _ w: Int, _ near: InlineArray<8, V>) -> (cost: Int, v: V) {
        let list = l << 6, usual = blocks.guess(l, 0, i, j, w, 0), px = blocks.x * 16 + i * 4, py = blocks.y * 16 + j * 4, size = w * 4
        let low = V(Int16(max(-px - size - 4, -Self.farthest)), Int16(max(-py - size - 4, -Self.farthest)))
        let high = V(Int16(min(layout.width - px + 4, Self.farthest)), Int16(min(layout.height - py + 4, reach)))
        var best = V.zero, cost = Int.max
        @inline(__always) func attempt(_ m: V, _ w: inout Self, _ target: borrowing Rows) {
            let m = m.clamped(lowerBound: low, upperBound: high), quarters = m &<< 2
            let (k, at) = w.blocks.place(list, 0, px, py, quarters, size)
            let c = Self.difference(w.blocks.pixels[k], at, w.layout.stride, target, size) &+ (w.bits(quarters &- usual) &* w.price) &>> 4
            if c < cost { cost = c; best = m }
        }
        for k in 0..<8 where k == 0 || near[k] != near[k - 1] { attempt((near[k] &+ 2) &>> 2, &self, target) }
        let wide: InlineArray<6, V> = [V(-2, 0), V(2, 0), V(-1, -2), V(1, -2), V(-1, 2), V(1, 2)], narrow: InlineArray<4, V> = [V(-1, 0), V(1, 0), V(0, -1), V(0, 1)]
        for _ in 0..<(w == 4 ? 16 : 4) {
            let from = best
            for k in 0..<6 { attempt(from &+ wide[k], &self, target) }
            if best == from { break }
        }
        let from = best
        for k in 0..<4 { attempt(from &+ narrow[k], &self, target) }

        // Between pixels, what is left has to be written, not only seen.
        best = best &<< 2; cost = .max
        let mask = w == 4 ? B(repeating: 255) : B(lowHalf: SIMD8(repeating: 255), highHalf: .zero)
        @inline(__always) func attemptBetween(_ m: V, _ w: inout Self, _ target: borrowing Rows) {
            let (k, at) = w.blocks.place(list, 0, px, py, m, size)
            Self.fetch(w.blocks.pixels[k], at, w.layout.stride, Int(m.x) & 3, Int(m.y) & 3, size, &w.guess)
            let c = Blocks.effort(w.guess, target, size, mask) &+ (w.bits(m &- usual) &* w.price) &>> 4
            if c < cost { cost = c; best = m }
        }
        attemptBetween(best, &self, target)
        if usual != best, (usual.y &>> 2) < high.y { attemptBetween(usual, &self, target) }
        for step in [Int16(2), 1] {
            for _ in 0..<2 {
                let from = best
                for k in 0..<4 { let m = from &+ narrow[k] &* step; if (m.y &>> 2) < high.y { attemptBetween(m, &self, target) } }
                if best == from { break }
            }
        }
        return (cost, best)
    }
    @inline(__always) private static func fetch(_ p: borrowing [UInt8], _ at: Int, _ stride: Int, _ fx: Int, _ fy: Int, _ h: Int, _ out: inout Rows) { Blocks.bright(p.span.bytes, at, stride, fx, fy, h, &out) }
    /// How different pixels are.
    @inline(__always) private static func difference(_ p: borrowing [UInt8], _ at: Int, _ stride: Int, _ target: borrowing Rows, _ n: Int) -> Int {
        let d = p.span.bytes, one = B(repeating: 1)
        var s = SIMD4<UInt32>.zero
        if n == 16 { for r in 0..<16 { s = s.adding(products: Blocks.load(d, at &+ r &* stride).distance(to: target[r]), one) } }
        else { for r in 0..<8 { s = s.adding(products: B(lowHalf: d.load(fromByteOffset: at &+ r &* stride, as: SIMD8<UInt8>.self), highHalf: .zero).distance(to: target[r]), one) } }
        return Int(s.wrappedSum())
    }
    /// How the motion of a piece differs from what is expected.
    private mutating func change(_ l: Int, _ i: Int, _ j: Int, _ w: Int, _ h: Int, _ shape: Int) {
        let g = blocks.guess(l, 0, i, j, w, shape), m = blocks.v[(l << 6 + cell(i, j)) & 127] &- g, a = blocks.change[cell(i - 1, j) & 63], b = blocks.change[cell(i, j - 1) & 63]
        var size = SIMD2<UInt8>.zero
        for k in 0..<2 {
            let sum = Int(a[l * 2 + k]) + Int(b[l * 2 + k]), base = k == 0 ? 40 : 47, n = Int(m[k].magnitude)
            out.bit(base + (sum > 2 ? 1 : 0) + (sum > 32 ? 1 : 0), n > 0 ? 1 : 0)
            if n == 0 { continue }
            for e in 1..<min(n, 9) { out.bit(base + min(e + 2, 6), 1) }
            if n < 9 { out.bit(base + min(n + 2, 6), 0) } else { out.long(n - 9, 3) }
            out.even(m[k] < 0 ? 1 : 0)
            size[k] = UInt8(min(n, 127))
        }
        for r in j..<j + h { for q in i..<i + w { let c = cell(q, r) & 63; blocks.change[c][l * 2] = size[0]; blocks.change[c][l * 2 + 1] = size[1] } }
    }

    // MARK: - From around a block

    /// Writes a block that is guessed from around it, unless that takes more than `limit`.
    @discardableResult private mutating func alone(limit: Int) -> Bool {
        let at = blocks.at, p = layout.start + blocks.y * 16 * layout.stride + blocks.x * 16
        let around = H264Blocks<UInt8>.Around(left: blocks.hasLeft, top: blocks.hasTop, corner: blocks.hasCorner, right: blocks.hasRight)
        let kinds: InlineArray<4, Bool> = [around.top, around.left, true, around.left && around.top && around.corner]
        var best = 2, cost = Int.max
        for k in [2, 0, 1, 3] where kinds[k] {
            Blocks.whole(&blocks.planes[0], p, layout.stride, 16, 16, k, around.left, around.top)
            load(blocks.planes[0], p, layout.stride)
            let c = Blocks.effort(guess, bright, 16, B(repeating: 255)) + (k == 2 ? 3 : 4) * price >> 4
            if c < cost { cost = c; best = k }
        }
        if cost >= limit { return false }
        // Large ones are what most turn out to be, so the small ones have to be better than those.
        hasEights = false
        var isSmall = false
        if let c = pieces(p, around, limit: cost, isLarge: true) {
            let kept = levels, places = filled, d = blocks.direction
            isSmall = true
            hasEights = pieces(p, around, limit: c, isLarge: false) == nil
            if hasEights { levels = kept; filled = places; blocks.direction = d }
        } else { isSmall = pieces(p, around, limit: cost, isLarge: false) != nil }
        blocks.kinds[at] = isSmall ? hasEights ? .middle : .small : .whole
        blocks.keepNoMotion()
        if !isWhole { blocks.forgetMotion(); skip(false) }
        var parts = 0
        if isSmall { parts = cut(isIntra: true) } else {
            Blocks.whole(&blocks.planes[0], p, layout.stride, 16, 16, best, around.left, around.top)
            load(blocks.planes[0], p, layout.stride)
            wholeLevels()
            for k in 0..<16 where filled[k] != 0 { parts = 15 }
        }
        // The colours.
        let c = layout.colorStart + blocks.y * 8 * layout.colorStride + blocks.x * 8, t = layout.colorStride
        var color = 0
        cost = .max
        for k in 0..<4 {
            let kind = [2, 1, 0, 3][k]
            guard kinds[kind] else { continue }
            Blocks.whole(&blocks.planes[1], c, t, 8, 8, kind, around.left, around.top, isColor: true); Blocks.whole(&blocks.planes[2], c, t, 8, 8, kind, around.left, around.top, isColor: true)
            loadColors(c)
            let e = Blocks.effort(guess, colors, 8, B(repeating: 255)) + (k == 0 ? 1 : k == 1 ? 2 : 3) * price >> 4
            if e < cost { cost = e; color = k }
        }
        let kind = [2, 1, 0, 3][color]
        Blocks.whole(&blocks.planes[1], c, t, 8, 8, kind, around.left, around.top, isColor: true); Blocks.whole(&blocks.planes[2], c, t, 8, 8, kind, around.left, around.top, isColor: true)
        loadColors(c)
        parts |= colorLevels(colorIntra, isIntra: true) << 4

        write(kind: isSmall ? 0 : 1 + best + parts >> 4 * 4 + (parts & 15 != 0 ? 12 : 0))
        if isSmall {
            writeEights()
            for k in stride(from: 0, to: 16, by: hasEights ? 4 : 1) {
                let i = k & 1 | k >> 1 & 2, j = k >> 1 & 1 | k >> 2 & 2, usual = blocks.usualDirection(i, j), d = Int(blocks.direction[cell(i, j) & 63])
                out.bit(68, d == usual ? 1 : 0)
                if d != usual { let v = d > usual ? d - 1 : d; for b in 0..<3 { out.bit(69, v >> b & 1) } }
            }
            blocks.keepDirections()
        }
        blocks.colorKinds[at] = UInt8(color)
        out.bit(64 + (blocks.hasLeft && blocks.colorKinds[blocks.leftAt] != 0 ? 1 : 0) + (blocks.hasTop && blocks.colorKinds[blocks.topAt] != 0 ? 1 : 0), color > 0 ? 1 : 0)
        if color > 0 { out.bit(67, color > 1 ? 1 : 0); if color > 1 { out.bit(67, color > 2 ? 1 : 0) } }
        if isSmall { write(parts: parts) }
        rest(parts, isSmall ? -1 : best)
        return true
    }
    /// Guesses four large or 16 small parts, each from those before it. Returns what that takes, or nothing if it is more than `limit`.
    private mutating func pieces(_ p: Int, _ around: H264Blocks<UInt8>.Around, limit: Int, isLarge: Bool) -> Int? {
        blocks.beginDirections()
        let s = layout.stride
        var cost = (isLarge ? 6 : 12) * price >> 4
        if isLarge {
            for q in 0..<4 {
                let i = (q & 1) * 2, j = q & 2, a = p + j * 4 * s + i * 4, usual = blocks.usualDirection(i, j)
                let l = i > 0 || around.left, t = j > 0 || around.top, c = i > 0 && j > 0 || i > 0 && around.top || j > 0 && around.left || q == 0 && around.corner, r = q == 0 ? around.top : q == 1 ? around.right : q == 2
                var target = Rows(repeating: .zero), best = 2, least = Int.max
                let mask = B(lowHalf: SIMD8(repeating: 255), highHalf: .zero)
                for r in 0..<8 { target[r] = B(lowHalf: i == 0 ? bright[(j * 4 + r) & 15].lowHalf : bright[(j * 4 + r) & 15].highHalf, highHalf: .zero) }
                for d in 0..<9 {
                    guard d == 2 || (d == 0 || d == 3 || d == 7 ? t : d == 1 || d == 8 ? l : l && t && c) else { continue }
                    Blocks.small(&blocks.planes[0], a, s, 8, d, l, t, c, r)
                    load(blocks.planes[0], a, s, 8)
                    let e = Blocks.effort8(guess, target, 8, mask) + (d == usual ? price : 4 * price) >> 4
                    if e < least { least = e; best = d }
                }
                cost += least
                if cost >= limit { return nil }
                Blocks.small(&blocks.planes[0], a, s, 8, best, l, t, c, r)
                load(blocks.planes[0], a, s, 8)
                for y in 0..<2 { for x in 0..<2 { blocks.direction[cell(i + x, j + y) & 63] = Int8(best) } }
                var e = Blocks.Eight(repeating: .zero)
                for r in 0..<8 { e[r] = Blocks.wide(target[r]).lowHalf &- Blocks.wide(guess[r]).lowHalf }
                fit8(q, &e, intra)
                if put8(q, intra.scale * 64) { Blocks.add8(&blocks.numbers, q * 64, &blocks.planes[0], a, s) }
            }
            return cost
        }
        for k in 0..<16 {
            let i = k & 1 | k >> 1 & 2, j = k >> 1 & 1 | k >> 2 & 2, a = p + j * 4 * s + i * 4, o = blocks.around(i, j, around), usual = blocks.usualDirection(i, j)
            let target = B(lowHalf: SIMD8(lowHalf: four(j * 4, i), highHalf: four(j * 4 + 1, i)), highHalf: SIMD8(lowHalf: four(j * 4 + 2, i), highHalf: four(j * 4 + 3, i)))
            var best = 2, least = Int.max
            for d in 0..<9 {
                guard d == 2 || (d == 0 || d == 3 || d == 7 ? o.top : d == 1 || d == 8 ? o.left : o.left && o.top && o.corner) else { continue }
                Blocks.small(&blocks.planes[0], a, s, 4, d, o.left, o.top, o.corner, o.right)
                let e = Blocks.effort(square(blocks.planes[0], a, s), target) + (d == usual ? price : 4 * price) >> 4
                if e < least { least = e; best = d }
            }
            cost += least
            if cost >= limit { return nil }
            Blocks.small(&blocks.planes[0], a, s, 4, best, o.left, o.top, o.corner, o.right)
            blocks.direction[cell(i, j) & 63] = Int8(best)
            let left = Blocks.wide(target) &- Blocks.wide(square(blocks.planes[0], a, s))
            let rows: Blocks.Four = [W(lowHalf: SIMD8(lowHalf: left.lowHalf.lowHalf, highHalf: .zero), highHalf: .zero), W(lowHalf: SIMD8(lowHalf: left.lowHalf.highHalf, highHalf: .zero), highHalf: .zero),
                                     W(lowHalf: SIMD8(lowHalf: left.highHalf.lowHalf, highHalf: .zero), highHalf: .zero), W(lowHalf: SIMD8(lowHalf: left.highHalf.highHalf, highHalf: .zero), highHalf: .zero)]
            levels[k] = intra(Blocks.frequencies(rows)[0]); filled[k] = Blocks.places(levels[k])
            if filled[k] != 0 { put(k, k * 16, (0 * 52 + intra.scale) * 16); Blocks.add4(&blocks.numbers, k * 16, &blocks.planes[0], a, s) }
        }
        return cost
    }
    @inline(__always) private func four(_ r: Int, _ i: Int) -> SIMD4<UInt8> { let v = bright[r & 15], h = i < 2 ? v.lowHalf : v.highHalf; return i & 1 == 0 ? h.lowHalf : h.highHalf }
    @inline(__always) private func square(_ p: borrowing [UInt8], _ at: Int, _ s: Int) -> B {
        let d = p.span.bytes
        @inline(__always) func row(_ r: Int) -> SIMD4<UInt8> { d.load(fromByteOffset: at &+ r &* s, as: SIMD4<UInt8>.self) }
        return B(lowHalf: SIMD8(lowHalf: row(0), highHalf: row(1)), highHalf: SIMD8(lowHalf: row(2), highHalf: row(3)))
    }
    private mutating func load(_ p: borrowing [UInt8], _ at: Int, _ s: Int, _ n: Int = 16) { let d = p.span.bytes; for r in 0..<n { guess[r] = Blocks.load(d, at &+ r &* s) } }
    private mutating func loadColors(_ at: Int) {
        let u = blocks.planes[1].span.bytes, v = blocks.planes[2].span.bytes, s = layout.colorStride
        for r in 0..<8 { guess[r] = B(lowHalf: u.load(fromByteOffset: at &+ r &* s, as: SIMD8<UInt8>.self), highHalf: v.load(fromByteOffset: at &+ r &* s, as: SIMD8<UInt8>.self)) }
    }

    // MARK: - What is left

    /// Finds what is left of a block that came from another picture. Returns which quarters have numbers, and above that, what colours have.
    /// - Parameter isFinal: Whether this is more than a question if anything is left at all.
    private mutating func fit(isFinal: Bool) -> Int {
        load(blocks.planes[0], layout.start + blocks.y * 16 * layout.stride + blocks.x * 16, layout.stride)
        let all = B(repeating: 255)
        hasEights = isFinal && Blocks.effort8(bright, guess, 16, all) < Blocks.effort(bright, guess, 16, all)
        if hasEights {
            for q in 0..<4 {
                var e = Blocks.Eight(repeating: .zero)
                for r in 0..<8 { let k = (q & 2) * 4 + r, v = Blocks.wide(bright[k & 15]) &- Blocks.wide(guess[k & 15]); e[r] = q & 1 == 0 ? v.lowHalf : v.highHalf }
                fit8(q, &e, inter)
            }
        } else { for j in 0..<4 {
            let f = Blocks.frequencies(left(bright, j * 4))
            for i in 0..<4 { let k = i & 1 | (j & 1) << 1 | (i & 2) << 1 | (j & 2) << 2; levels[k] = inter(f[i]); filled[k] = Blocks.places(levels[k]) }
        } }
        let parts = cut(isIntra: false)
        loadColors(layout.colorStart + blocks.y * 8 * layout.colorStride + blocks.x * 8)
        return parts | colorLevels(colorInter, isIntra: false) << 4
    }
    /// The numbers of 8 by 8 pixels, in the order in which they are written.
    private mutating func fit8(_ q: Int, _ e: inout Blocks.Eight, _ steps: Steps) {
        Blocks.frequencies8(&e)
        for k in 0..<4 { levels[q * 4 + k] = .zero; filled[q * 4 + k] = 0 }
        for r in 0..<8 {
            let v = steps.row(r, e[r])
            var m = Blocks.places(W(lowHalf: v, highHalf: .zero))
            while m != 0 {
                let c = m.trailingZeroBitCount, o = Int(order8[(r * 8 + c) & 63]), k = q * 4 + o >> 4
                m &= m &- 1
                levels[k][o & 15] = v[c & 7]; filled[k] |= 1 << UInt16(o & 15)
            }
        }
    }
    /// Puts them where whoever reads them has them. Returns whether there are any.
    private mutating func put8(_ q: Int, _ factors: Int) -> Bool {
        var m = all(q)
        if m == 0 { return false }
        while m != 0 { let i = m.trailingZeroBitCount; m &= m &- 1; blocks.put(Int32(levels[q * 4 + i >> 4][i & 15]), i, q * 64, factors, 2) }
        return true
    }
    /// A bit for each of the 64 numbers of a quarter that isn't 0.
    @inline(__always) private func all(_ q: Int) -> UInt64 { UInt64(filled[q * 4]) | UInt64(filled[q * 4 + 1]) << 16 | UInt64(filled[q * 4 + 2]) << 32 | UInt64(filled[q * 4 + 3]) << 48 }
    @inline(__always) private func left(_ target: borrowing Rows, _ r: Int) -> Blocks.Four {
        [Blocks.wide(target[r & 15]) &- Blocks.wide(guess[r & 15]), Blocks.wide(target[(r &+ 1) & 15]) &- Blocks.wide(guess[(r &+ 1) & 15]),
         Blocks.wide(target[(r &+ 2) & 15]) &- Blocks.wide(guess[(r &+ 2) & 15]), Blocks.wide(target[(r &+ 3) & 15]) &- Blocks.wide(guess[(r &+ 3) & 15])]
    }
    /// How much would be lost without the numbers of a small block: 9 if one of them isn't 1 or -1, and less, the more zeros are around them.
    @inline(__always) private static func worth(_ v: W, _ filled: UInt16) -> Int {
        if filled == 0 { return 0 }
        if (v.lowHalf.magnitudes | v.highHalf.magnitudes).max() > 1 { return 9 }
        var m = UInt32(filled), sum = 0
        while m != 0 {
            let i = 31 - m.leadingZeroBitCount
            m ^= 1 << UInt32(i)
            let zeros = i - (32 - m.leadingZeroBitCount)
            sum += zeros == 0 ? 3 : zeros < 3 ? 2 : zeros < 6 ? 1 : 0
        }
        return sum
    }
    /// Which quarters have numbers. A few small ones that are alone cost more than they show, unless others are guessed from them.
    private mutating func cut(isIntra: Bool) -> Int {
        var parts = 0, sum = 0
        for q in 0..<4 {
            var n = 0
            if hasEights, !isIntra {
                // Larger blocks have longer runs of zeros, which cost less.
                var m = all(q)
                if m != 0 {
                    for k in 0..<4 { let v = levels[q * 4 + k]; if (v.lowHalf.magnitudes | v.highHalf.magnitudes).max() > 1 { n = 9 } }
                    while m != 0, n < 9 { let i = 63 - m.leadingZeroBitCount; m ^= 1 << UInt64(i); let zeros = i - (64 - m.leadingZeroBitCount); n += zeros < 4 ? 3 : zeros < 12 ? 2 : zeros < 24 ? 1 : 0 }
                }
            } else { for k in 0..<4 { n += isIntra ? filled[q * 4 + k] != 0 ? 9 : 0 : Self.worth(levels[q * 4 + k], filled[q * 4 + k]) } }
            if n < 4 { for k in 0..<4 { filled[q * 4 + k] = 0 } } else { parts |= 1 << q; sum += n }
        }
        if sum < 6 { for k in 0..<16 { filled[k] = 0 }; return 0 }
        return parts
    }
    /// A block that is guessed as a whole keeps the means of its small blocks apart.
    private mutating func wholeLevels() {
        var means = InlineArray<16, Int>(repeating: 0)
        for j in 0..<4 {
            let f = Blocks.frequencies(left(bright, j * 4))
            for i in 0..<4 {
                let k = i & 1 | (j & 1) << 1 | (i & 2) << 1 | (j & 2) << 2
                var v = f[i]
                means[j * 4 + i] = Int(v[0]); v[0] = 0
                levels[k] = intra(v); filled[k] = Blocks.places(levels[k])
            }
        }
        var sum = 0
        for k in 0..<16 { sum += Self.worth(levels[k], filled[k]) }
        if sum < 6 { for k in 0..<16 { filled[k] = 0 } }
        for step in [1, 4] {
            for i in 0..<4 {
                let o = step == 1 ? i * 4 : i, a = means[o], b = means[o + step], c = means[o + 2 * step], d = means[o + 3 * step]
                means[o] = a + b + c + d; means[o + step] = a + b - c - d; means[o + 2 * step] = a - b - c + d; means[o + 3 * step] = a - b + c - d
            }
        }
        var v = W.zero
        for i in 0..<16 { v[i] = intra.mean((means[Int(H264Matrices.zigzag4[i])] + 1) >> 1) }
        levels[24] = v; filled[24] = Blocks.places(v)
    }
    /// The same for both colours: 0 if nothing is left, 1 for means only, and 2 for more.
    private mutating func colorLevels(_ steps: Steps, isIntra: Bool) -> Int {
        var means = InlineArray<8, Int>(repeating: 0), sum = SIMD2(0, 0)
        for j in 0..<2 {
            let f = Blocks.frequencies(left(colors, j * 4))
            for i in 0..<4 {
                var v = f[i]
                let c = i >> 1, k = 16 + c * 4 + j * 2 + i & 1
                means[k - 16] = Int(v[0]); v[0] = 0
                levels[k] = steps(v); filled[k] = Blocks.places(levels[k]); sum[c] += Self.worth(levels[k], filled[k])
            }
        }
        var most = 0
        for c in 0..<2 {
            if sum[c] < 7 { for k in 0..<4 { filled[16 + c * 4 + k] = 0 } } else { most = 2 }
            let a = means[c * 4], b = means[c * 4 + 1], d = means[c * 4 + 2], e = means[c * 4 + 3]
            var v = W.zero
            v[0] = steps.mean(a + b + d + e); v[1] = steps.mean(a - b + d - e); v[2] = steps.mean(a + b - d - e); v[3] = steps.mean(a - b - d + e)
            levels[25 + c] = v; filled[25 + c] = Blocks.places(v)
            if filled[25 + c] != 0 { most = max(most, 1) }
        }
        return most
    }
    /// Puts the numbers of a small block where whoever reads them has them.
    @inline(__always) private mutating func put(_ k: Int, _ base: Int, _ factors: Int) {
        var m = filled[k]
        while m != 0 { let i = m.trailingZeroBitCount; m &= m &- 1; blocks.put(Int32(levels[k][i]), i, base, factors, 1) }
    }

    // MARK: - What is written

    private mutating func write(kind: Int) {
        let base: Int, s: Int
        if blocks.isTwo {
            base = 32; s = 0
            writeIsOpen(false)
            out.bit(30, 1); out.bit(31, 1); out.bit(32, 1); out.bit(32, 0); out.bit(32, 1); out.bit(32, kind > 0 ? 1 : 0)
        } else if isWhole {
            func isOther(_ has: Bool, _ at: Int) -> Int { has && blocks.kinds[at] != .small && blocks.kinds[at] != .middle ? 1 : 0 }
            base = 5; s = 1
            out.bit(3 + isOther(blocks.hasLeft, blocks.leftAt) + isOther(blocks.hasTop, blocks.topAt), kind > 0 ? 1 : 0)
        } else { base = 17; s = 0; out.bit(14, 1); out.bit(17, kind > 0 ? 1 : 0) }
        if kind == 0 { return }
        out.end(false)
        let k = kind - 1, colors = k / 4 % 3
        out.bit(base + 1, k >= 12 ? 1 : 0)
        out.bit(base + 2, colors > 0 ? 1 : 0)
        if colors > 0 { out.bit(base + 2 + s, colors - 1) }
        out.bit(base + 3 + s, k >> 1 & 1); out.bit(base + 3 + 2 * s, k & 1)
    }
    private mutating func write(parts c: Int) {
        let a = blocks.hasLeft ? Int(blocks.quarters[blocks.leftAt]) : 15, b = blocks.hasTop ? Int(blocks.quarters[blocks.topAt]) : 15
        out.bit(73 + (a >> 1 & 1 ^ 1) + 2 * (b >> 2 & 1 ^ 1), c & 1)
        out.bit(73 + (c & 1 ^ 1) + 2 * (b >> 3 & 1 ^ 1), c >> 1 & 1)
        out.bit(73 + (a >> 3 & 1 ^ 1) + 2 * (c & 1 ^ 1), c >> 2 & 1)
        out.bit(73 + (c >> 2 & 1 ^ 1) + 2 * (c >> 1 & 1 ^ 1), c >> 3 & 1)
        let l = blocks.hasLeft ? a >> 4 : 0, t = blocks.hasTop ? b >> 4 : 0, k = c >> 4
        out.bit(77 + (l != 0 ? 1 : 0) + (t != 0 ? 2 : 0), k > 0 ? 1 : 0)
        if k > 0 { out.bit(81 + (l == 2 ? 1 : 0) + (t == 2 ? 2 : 0), k - 1) }
    }
    /// Writes what is left, and makes the pixels as whoever reads it does.
    private mutating func rest(_ parts: Int, _ whole: Int) {
        let at = blocks.at
        blocks.quarters[at] = UInt8(parts)
        if parts != 0 || whole >= 0 {
            let d = inter.scale - blocks.scale
            var n = d > 0 ? 2 * d - 1 : -2 * d, c = blocks.lastChange != 0 ? 1 : 0
            while n > 0 { out.bit(60 + c, 1); c = 2 + c >> 1; n -= 1 }
            out.bit(60 + c, 0)
            blocks.lastChange = d; blocks.scale = inter.scale
            blocks.beginCounts()
            numbers(parts, whole >= 0)
            blocks.keepCounts()
        } else { blocks.lastChange = 0; blocks.keepCounts(isEmpty: true) }
        blocks.scales[at] = UInt8(blocks.scale)
        blocks.make(parts, whole, hasEights && whole < 0)
    }
    /// The numbers of a small block, of one of six kinds.
    private mutating func numbers(_ kind: Int, _ k: Int, _ n: Int) {
        let place = [105, 120, 134, 149, 152][kind], last = [166, 181, 195, 210, 213][kind], size = [227, 237, 247, 257, 266][kind], v = levels[k], first = n == 15 ? 1 : 0
        out.numbers(n, UInt64(filled[k]) >> UInt64(first), at: place, last, size, most: kind == 3 ? 3 : 4, { Int(v[($0 &+ first) & 15]) }) { ($0, $0) }
    }
    private mutating func numbers(_ parts: Int, _ isWhole: Bool) {
        let at = blocks.at, isIntra = blocks.kinds[at].isIntra, missing = isIntra ? 1 : 0
        @inline(__always) func near(_ l: UInt8, _ t: UInt8) -> Int { (l == 64 ? missing : l > 0 ? 1 : 0) + 2 * (t == 64 ? missing : t > 0 ? 1 : 0) }
        @inline(__always) func means(_ f: UInt8, _ b: borrowing H264Blocks<UInt8>) -> Int { (b.hasLeft ? b.flags[b.leftAt] & f != 0 ? 1 : 0 : missing) + 2 * (b.hasTop ? b.flags[b.topAt] & f != 0 ? 1 : 0 : missing) }
        var numbered: UInt16 = 0
        if isWhole {
            out.bit(85 + means(1, blocks), filled[24] != 0 ? 1 : 0)
            if filled[24] != 0 {
                blocks.flags[at] |= 1; numbers(0, 24, 16)
                for i in 0..<16 { blocks.put(Int32(levels[24][i]), i, 0, 0, 0) }
                blocks.spread(blocks.scale)
            }
        }
        for k in 0..<16 where parts >> (k >> 2) & 1 == 1 {
            let i = k & 1 | k >> 1 & 2, j = k >> 1 & 1 | k >> 2 & 2, c = cell(i, j) & 63, isThere = filled[k] != 0
            if hasEights, !isWhole {
                blocks.count[c] = 1; numbered |= 1 << UInt16(i + j * 4)
                if k & 3 != 0 { continue }
                let q = k >> 2, places = blocks.place8, lasts = blocks.last8, levels = levels
                out.numbers(64, all(q), at: 402, 417, 426, most: 4, { Int(levels[k + $0 >> 4][$0 & 15]) }) { (Int(places[$0 & 63]), Int(lasts[$0 & 63])) }
                _ = put8(q, ((isIntra ? 0 : 52) + blocks.scale) * 64)
                continue
            }
            out.bit(85 + (isWhole ? 4 : 8) + near(blocks.count[(c - 1) & 63], blocks.count[(c - 8) & 63]), isThere ? 1 : 0)
            blocks.count[c] = isThere ? 1 : 0
            if isThere { numbers(isWhole ? 1 : 2, k, isWhole ? 15 : 16); put(k, k * 16, ((isIntra ? 0 : 3) * 52 + blocks.scale) * 16); numbered |= 1 << UInt16(i + j * 4) }
        }
        blocks.numbered[at] = numbered
        guard parts >> 4 != 0 else { return }
        for c in 0..<2 {
            let f = UInt8(2 << c), k = 25 + c
            out.bit(97 + means(f, blocks), filled[k] != 0 ? 1 : 0)
            if filled[k] != 0 {
                blocks.flags[at] |= f; numbers(3, k, 4)
                for i in 0..<4 { blocks.put(Int32(levels[k][i]), i, 16 + c * 16, 0, 5) }
                blocks.spreadColor(c, isIntra)
            }
        }
        guard parts >> 5 != 0 else { return }
        for k in 0..<8 {
            let c = k >> 2, p = (64 + c * 64 + cell(k & 1, k >> 1 & 1)) & 255, isThere = filled[16 + k] != 0
            out.bit(101 + near(blocks.count[(p - 1) & 255], blocks.count[(p - 8) & 255]), isThere ? 1 : 0)
            blocks.count[p] = isThere ? 1 : 0
            if isThere { numbers(4, 16 + k, 15); put(16 + k, 256 + c * 256 + (k & 3) * 16, (((isIntra ? 1 : 4) + c) * 52 + blocks.colorScale(c)) * 16); blocks.isMean[16 + c * 16 + k & 3] = 2 }
        }
    }
}
