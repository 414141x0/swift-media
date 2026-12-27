// Film/VP8Blocks.swift
// Makes the pictures of VP8 films.

import MediaBits

/// Makes pictures, one after the other.
struct VP8Maker: ~Copyable {
    private var blocks: VP8Blocks?, layout: PictureLayout?
    mutating func begin(_ j: VP8Job) {
        if layout != j.frame.layout { layout = j.frame.layout; blocks = VP8Blocks(j.frame.layout) }
        blocks!.begin(j)
    }
    mutating func goOn() -> Progress { blocks!.goOn() }
}

/// What 16 by 16 pixels are.
struct VP8Unit {
    /// How they are filled: with an average, a slope, what is above or to the left, each small block in its own way, or from another picture: from
    /// the same place, from one that they share, or from one for each block.
    enum Kind: UInt8 { case average, slope, above, left, small, still, moved, split }
    var kind = Kind.average, color = 0, segment = 0
    /// Which picture they come from: 0 is this one.
    var from = 0
    var motion = SIMD2<Int16>.zero
    /// The same for each block of 4 × 4, if those have ways of their own.
    var small = InlineArray<16, UInt8>(repeating: 0), motions = InlineArray<16, SIMD2<Int16>>(repeating: .zero)
    /// Up to where each block has numbers: sixteen of the brightness, and four for each colour.
    var ends = InlineArray<24, UInt8>(repeating: 0)
    var filter = VP8Filter(level: 0, sharpness: 0, isKey: true, isInside: false)

    @inline(__always) func motion(_ i: Int) -> SIMD2<Int16> { kind == .split ? motions[i & 15] : motion }
    /// The last row of pixels that is needed of another picture, from the first one of the unit on.
    var reach: Int {
        if kind != .split { return 21 &+ Int(motion.y) &>> 3 }
        var m = Int(motions[0].y)
        for i in 1..<16 { m = max(m, Int(motions[i].y) &+ i &>> 2 &* 32) }
        return 9 &+ m &>> 3
    }
}

struct VP8Blocks: ~Copyable {
    typealias V = SIMD2<Int16>
    let layout: PictureLayout, across: Int, down: Int
    private var planes: Planes, job: VP8Job?
    /// The units of a row and those above, with one more at the left that says nothing.
    private var units: [VP8Unit], above: [VP8Unit]
    /// 400 numbers for each: sixteen for each block and for the averages. All are zero where nothing was read.
    private var numbers: [Int16]
    // How small blocks were filled, and whether blocks nearby had any numbers: four of the brightness, two for each colour, and one of the averages.
    private var kindsAbove: [UInt8], kindsLeft = InlineArray<4, UInt8>(repeating: 0), someAbove: [UInt8], someLeft = InlineArray<9, UInt8>(repeating: 0)
    /// The last lines of the row above, before they were softened. There is one pixel more to the left, and four to the right.
    private var lineY: [UInt8], lineU: [UInt8], lineV: [UInt8]
    private var segments: [UInt8]
    // How far it is.
    private var x = 0, y = 0, isRead = false, bandsOut = 0, place = LikelyBits.Place(), places: [LikelyBits.Place] = []
    /// The bands of other pictures that were used already.
    private var pixels: [[UInt8]] = [], rows = Rows(repeating: .zero)
    private let taps = VP8Tables.taps

    init(_ l: PictureLayout) {
        layout = l; across = l.width / 16; down = l.height / 16
        planes = Planes(l)
        units = [VP8Unit](repeating: VP8Unit(), count: across + 1); above = units
        numbers = [Int16](repeating: 0, count: across * 400)
        kindsAbove = [UInt8](repeating: 0, count: across * 4); someAbove = [UInt8](repeating: 0, count: across * 9)
        lineY = [UInt8](repeating: 127, count: across * 16 + 21); lineU = [UInt8](repeating: 127, count: across * 8 + 9); lineV = lineU
        segments = [UInt8](repeating: 0, count: across * down)
    }

    mutating func begin(_ j: VP8Job) {
        job = j; x = 0; y = 0; isRead = false; bandsOut = 0
        place = j.look.place; places = [LikelyBits.Place](repeating: LikelyBits.Place(), count: j.look.parts.count)
        for i in above.indices { above[i] = VP8Unit() }
        for i in kindsAbove.indices { kindsAbove[i] = 0 }
        for i in someAbove.indices { someAbove[i] = 0 }
        for i in lineY.indices { lineY[i] = 127 }
        for i in lineU.indices { lineU[i] = 127; lineV[i] = 127 }
        pixels.removeAll(keepingCapacity: true)
        for _ in 0..<3 * layout.count { pixels.append([]) }
    }
    /// Goes on until another band is done, or something of another picture is missing.
    mutating func goOn() -> Progress {
        guard let j = job else { return .done }
        while y < down {
            if !isRead {
                if let m = j.map {
                    let k = layout.band(y * 16)
                    if k >= m.count { return .waits(m, k) }
                    let r = (y - k * layout.high / 16) * across, s = m.band(k)
                    for i in 0..<across { segments[y * across + i] = s.marks[r + i] }
                }
                read(j)
                isRead = true; x = 0
                // What is to the left of the picture.
                for i in 0..<16 { planes.y[layout.start + (y * 16 + i) * layout.stride - 1] = 129 }
                for i in 0..<8 { let k = layout.colorStart + (y * 8 + i) * layout.colorStride - 1; planes.u[k] = 129; planes.v[k] = 129 }
            }
            while x < across {
                let from = units[x + 1].from
                if from > 0 {
                    let f = j.others[from - 1], k = layout.band(y * 16 + units[x + 1].reach)
                    if k >= f.count { return .waits(f, k) }
                }
                draw(j, units[x + 1])
                x += 1
            }
            keep()
            if j.look.level > 0 { for x in 0..<across where units[x + 1].filter.limit > 0 { units[x + 1].filter.apply(&planes, layout, x, y, isSimple: j.look.isSimple) } }
            swap(&units, &above)
            y += 1; isRead = false
            // The last three rows of pixels still change with the next units.
            if show(y == down ? layout.height : y * 16 - 8, j) { return .more }
        }
        job = nil
        return .done
    }
    /// Gives away the bands that are complete with the first rows of pixels.
    private mutating func show(_ rows: Int, _ j: VP8Job) -> Bool {
        let before = bandsOut
        while bandsOut < layout.count, rows >= min((bandsOut + 1) * layout.high, layout.height) {
            let k = bandsOut
            var all: [UInt8] = []
            all.reserveCapacity(layout.size(k) + 16)
            layout.add(k, &planes.y, isColor: false, to: &all); layout.add(k, &planes.u, isColor: true, to: &all); layout.add(k, &planes.v, isColor: true, to: &all)
            // Sixteen pixels are always read at once, even where fewer are left.
            for _ in 0..<16 { all.append(0) }
            j.frame.add(Band(bytes: all, marks: j.look.readsMap ? [UInt8](segments[k * layout.high / 16 * across..<min((k + 1) * layout.high / 16, down) * across]) : []))
            bandsOut += 1
        }
        return bandsOut > before
    }

    // MARK: - Numbers

    /// Reads the next row.
    private mutating func read(_ j: VP8Job) {
        let look = j.look, part = y & (places.count - 1), d = j.data.span.bytes
        var b = LikelyBits(d.extracting(look.first), place), bits = LikelyBits(d.extracting(look.parts[part]), places[part])
        kindsLeft = InlineArray(repeating: 0); someLeft = InlineArray(repeating: 0)
        for x in 0..<across {
            var u = VP8Unit()
            if look.readsMap { segments[y * across + x] = UInt8(b.next(look.mapOdds[0]) ? 2 + b.bit(look.mapOdds[2]) : b.bit(look.mapOdds[1])) }
            if look.readsMap || j.map != nil { u.segment = Int(segments[y * across + x]) }
            let isEmpty = look.canSkip && b.next(look.skipOdds)
            if look.isKey { readKind(&b, &u, x) } else if b.next(look.movedOdds) { readMotion(&b, look, &u, x) } else { readOtherKind(&b, look.odds, &u) }
            let isSmall = u.kind == .small || u.kind == .split
            var hasNumbers = false
            if isEmpty { for i in 0..<(isSmall ? 8 : 9) { someAbove[x * 9 + i] = 0; someLeft[i] = 0 } } else { hasNumbers = readNumbers(&bits, look, x, &u, isSmall) }
            u.filter = look.filter(segment: u.segment, from: u.from, kind: u.kind, isInside: isSmall || hasNumbers)
            units[x + 1] = u
        }
        places[part] = bits.place; place = b.place
    }
    @_lifetime(b: copy b)
    private static func readSmall(_ b: inout LikelyBits, _ odds: Span<UInt8>, _ p: Int) -> UInt8 {
        @inline(__always) func ask(_ k: Int, _ b: inout LikelyBits) -> Bool { b.next(odds[p &+ k]) }
        return if !ask(0, &b) { 0 } else if !ask(1, &b) { 1 } else if !ask(2, &b) { 2 }
            else if !ask(3, &b) { if !ask(4, &b) { 3 } else if !ask(5, &b) { 5 } else { 6 } }
            else if !ask(6, &b) { 4 } else if !ask(7, &b) { 7 } else if !ask(8, &b) { 8 } else { 9 }
    }
    /// How a unit is filled in a picture that needs no others.
    @_lifetime(b: copy b)
    private mutating func readKind(_ b: inout LikelyBits, _ u: inout VP8Unit, _ x: Int) {
        if !b.next(145) {
            u.kind = .small
            let modes = VP8Tables.modes
            for i in 0..<16 {
                let above = x * 4 + i & 3, left = i >> 2, m = Self.readSmall(&b, modes.span, (Int(kindsAbove[above]) * 10 + Int(kindsLeft[left])) * 9)
                u.small[i] = m; kindsAbove[above] = m; kindsLeft[left] = m
            }
        } else {
            u.kind = b.next(156) ? (b.next(128) ? .slope : .left) : (b.next(163) ? .above : .average)
            for i in 0..<4 { kindsAbove[x * 4 + i] = u.kind.rawValue; kindsLeft[i] = u.kind.rawValue }
        }
        u.color = !b.next(142) ? 0 : !b.next(114) ? 2 : b.next(183) ? 1 : 3
    }
    /// The same in any other picture.
    @_lifetime(b: copy b)
    private func readOtherKind(_ b: inout LikelyBits, _ o: VP8Look.Odds, _ u: inout VP8Unit) {
        u.kind = !b.next(o.kinds[0]) ? .average : !b.next(o.kinds[1]) ? (b.next(o.kinds[2]) ? .left : .above) : b.next(o.kinds[3]) ? .small : .slope
        if u.kind == .small {
            let odds: InlineArray<9, UInt8> = [120, 90, 79, 133, 87, 85, 80, 111, 151]
            for i in 0..<16 { u.small[i] = Self.readSmall(&b, odds.span, 0) }
        }
        u.color = !b.next(o.colors[0]) ? 0 : !b.next(o.colors[1]) ? 2 : b.next(o.colors[2]) ? 1 : 3
    }
    /// Which picture a unit comes from, and from where.
    @_lifetime(b: copy b)
    private func readMotion(_ b: inout LikelyBits, _ look: VP8Look, _ u: inout VP8Unit, _ x: Int) {
        u.from = b.next(look.lastOdds) ? 2 + b.bit(look.goldenOdds) : 1
        // How those around it moved, and how much each of these counts. The first is none at all.
        var near = InlineArray<4, V>(repeating: .zero), counts = InlineArray<4, Int>(repeating: 0), n = 0
        for k in 0..<3 {
            let from = k == 1 ? units[x].from : above[k == 0 ? x + 1 : x].from, weight = k == 2 ? 1 : 2
            if from == 0 { continue }
            var m = k == 1 ? units[x].motion : above[k == 0 ? x + 1 : x].motion
            if m == .zero { counts[0] += weight; continue }
            if look.isTurned[from] != look.isTurned[u.from] { m = .zero &- m }
            if n == 0 || m != near[n] { n += 1; near[n] = m }
            counts[n] += weight
        }
        if counts[3] > 0, near[n] == near[1] { counts[1] += 1 }
        counts[3] = (above[x + 1].kind == .split ? 2 : 0) + (units[x].kind == .split ? 2 : 0) + (above[x].kind == .split ? 1 : 0)
        if counts[2] > counts[1] { counts.swapAt(1, 2); near.swapAt(1, 2) }
        if counts[1] >= counts[0] { near[0] = near[1] }
        /// Not farther outside of the picture than a unit is wide.
        func limited(_ m: V) -> V {
            V(Int16(min(max(Int(m.x), -(x + 1) * 128), (across - x) * 128)), Int16(min(max(Int(m.y), -(y + 1) * 128), (down - y) * 128)))
        }
        let odds = VP8Tables.near
        if !b.next(odds[counts[0]][0]) { u.kind = .still; return }
        u.kind = .moved
        if !b.next(odds[counts[1]][1]) { u.motion = limited(near[1]); return }
        if !b.next(odds[counts[2]][2]) { u.motion = limited(near[2]); return }
        let best = limited(near[0])
        if !b.next(odds[counts[3]][3]) { u.motion = best &+ Self.readChange(&b, look.odds.motion.span); return }
        u.kind = .split
        let shape = !b.next(110) ? 3 : !b.next(111) ? 2 : b.next(150) ? 1 : 0, parts = VP8Tables.parts, near4 = VP8Tables.nearSmall
        for p in 0..<[2, 2, 4, 16][shape] {
            @inline(__always) func part(_ k: Int) -> Int { shape == 3 ? k : Int(parts[shape * 16 + k]) }
            var k = 0
            while part(k) != p { k += 1 }
            let l = k & 3 == 0 ? units[x].motion(k + 3) : u.motions[k - 1], a = k < 4 ? above[x + 1].motion(k + 12) : u.motions[k - 4]
            let o = near4[l == a ? l == .zero ? 4 : 3 : a == .zero ? 2 : l == .zero ? 1 : 0]
            let m = !b.next(o[0]) ? l : !b.next(o[1]) ? a : !b.next(o[2]) ? .zero : best &+ Self.readChange(&b, look.odds.motion.span)
            while k < 16 { if part(k) == p { u.motions[k] = m }; k += 1 }
        }
        u.motion = u.motions[15]
    }
    @_lifetime(b: copy b)
    private static func readChange(_ b: inout LikelyBits, _ odds: Span<UInt8>) -> V {
        func one(_ o: Int, _ b: inout LikelyBits) -> Int16 {
            var v = 0
            if b.next(odds[o]) {
                for i in 0..<3 { v += b.bit(odds[o + 9 + i]) << i }
                for i in stride(from: 9, to: 3, by: -1) { v += b.bit(odds[o + 9 + i]) << i }
                // This one is known if there is nothing above it.
                if v & 0xFFF0 == 0 || b.next(odds[o + 12]) { v += 8 }
            } else if !b.next(odds[o + 2]) { v = !b.next(odds[o + 3]) ? b.bit(odds[o + 4]) : 2 + b.bit(odds[o + 5]) }
            else { v = !b.next(odds[o + 6]) ? 4 + b.bit(odds[o + 7]) : 6 + b.bit(odds[o + 8]) }
            if v > 0, b.next(odds[o + 1]) { v = -v }
            return Int16(v * 2)
        }
        let y = one(0, &b)
        return V(one(19, &b), y)
    }
    /// Reads the numbers of a unit. Returns whether there are any.
    @_lifetime(b: copy b)
    private mutating func readNumbers(_ b: inout LikelyBits, _ look: VP8Look, _ x: Int, _ unit: inout VP8Unit, _ isSmall: Bool) -> Bool {
        let steps = look.steps[unit.segment], to = x * 400, odds = look.odds.numbers.span
        var first = 0, kind = 3, any = false, left = someLeft, all = someAbove.mutableSpan, above = all._mutatingExtracting(x * 9..<x * 9 + 9), out = numbers.mutableSpan
        if !isSmall {
            // The averages of all blocks are written like a block of their own.
            let n = b.numbers(odds, 1, Int(above[8] &+ left[8]), steps.second, 0, &out, to &+ 384)
            if n > 0 { VP8Pixels.averages(&out, to); any = true }
            above[8] = n > 0 ? 1 : 0; left[8] = above[8]
            first = 1; kind = 0
        }
        for i in 0..<16 {
            let a = i & 3, l = i &>> 2, n = b.numbers(odds, kind, Int(above[a] &+ left[l]), steps.small, first, &out, to &+ i &* 16)
            above[a] = n > first ? 1 : 0; left[l] = above[a]
            unit.ends[i] = n > 1 ? UInt8(truncatingIfNeeded: n) : out[to &+ i &* 16] != 0 ? 1 : 0
            if n > first { any = true }
        }
        for i in 16..<24 {
            // Two by two for each colour.
            let from = 4 &+ (i &- 16) &>> 2 &* 2, a = from &+ i & 1, l = from &+ (i &>> 1) & 1, n = b.numbers(odds, 2, Int(above[a] &+ left[l]), steps.color, 0, &out, to &+ i &* 16)
            above[a] = n > 0 ? 1 : 0; left[l] = above[a]
            unit.ends[i] = n > 1 ? UInt8(truncatingIfNeeded: n) : out[to &+ i &* 16] != 0 ? 1 : 0
            if n > 0 { any = true }
        }
        someLeft = left
        return any
    }

    // MARK: - Pixels

    /// Remembers the last lines of a row as they are before they are softened.
    private mutating func keep() {
        let w = across * 16, from = layout.start + (y * 16 + 15) * layout.stride, half = layout.colorStart + (y * 8 + 7) * layout.colorStride
        lineY[0] = 129; lineU[0] = 129; lineV[0] = 129
        for x in 0..<w { lineY[x &+ 1] = planes.y[from &+ x] }
        for x in 0..<w / 2 { lineU[x &+ 1] = planes.u[half &+ x]; lineV[x &+ 1] = planes.v[half &+ x] }
        for x in 0..<4 { lineY[w &+ 1 &+ x] = lineY[w] }
    }
    /// Fills a unit, and adds the differences.
    private mutating func draw(_ j: VP8Job, _ unit: VP8Unit) {
        let w = layout.stride, half = layout.colorStride, at = layout.start &+ (y &* w &+ x) &* 16, color = layout.colorStart &+ (y &* half &+ x) &* 8, n = x &* 400
        if unit.from > 0 { move(j, unit) }
        var numbers = numbers.mutableSpan
        do {
            var s = planes.y.mutableSpan, to = s.mutableBytes
            if unit.kind == .small {
                let above = lineY.span
                for i in 0..<16 {
                    let bx = i & 3, by = i &>> 2, o = at &+ (by &* w &+ bx) &* 4, line = x &* 16 &+ bx &* 4
                    // From below on the left, around the corner, to the right above: L K J I X A … H.
                    var e = InlineArray<16, Int32>(repeating: 0)
                    for k in 0..<4 { e[3 &- k] = Int32(to.bytes.load(fromByteOffset: o &+ k &* w &- 1, as: UInt8.self)) }
                    // To the right of the last column there is only the row above, for all four.
                    for k in 0..<9 { e[4 &+ k] = by == 0 || bx == 3 && k > 4 ? Int32(above[line &+ k]) : Int32(to.bytes.load(fromByteOffset: o &- w &+ k &- 1, as: UInt8.self)) }
                    VP8Pixels.fill(&to, o, w, Int(unit.small[i]), e)
                    VP8Pixels.add(&numbers, n &+ i &* 16, unit.ends[i], &to, o, w)
                }
            } else {
                if unit.from == 0 { VP8Pixels.fill(&to, at, w, 16, Int(unit.kind.rawValue), lineY.span, x, y) }
                for i in 0..<16 { VP8Pixels.add(&numbers, n &+ i &* 16, unit.ends[i], &to, at &+ ((i &>> 2) &* w &+ i & 3) &* 4, w) }
            }
        }
        do { var s = planes.u.mutableSpan, to = s.mutableBytes; if unit.from == 0 { VP8Pixels.fill(&to, color, half, 8, unit.color, lineU.span, x, y) }; for i in 0..<4 { VP8Pixels.add(&numbers, n &+ (16 &+ i) &* 16, unit.ends[16 &+ i], &to, color &+ ((i &>> 1) &* half &+ i & 1) &* 4, half) } }
        do { var s = planes.v.mutableSpan, to = s.mutableBytes; if unit.from == 0 { VP8Pixels.fill(&to, color, half, 8, unit.color, lineV.span, x, y) }; for i in 0..<4 { VP8Pixels.add(&numbers, n &+ (20 &+ i) &* 16, unit.ends[20 &+ i], &to, color &+ ((i &>> 1) &* half &+ i & 1) &* 4, half) } }
    }
    /// Takes the pixels from where they were in another picture.
    private mutating func move(_ j: VP8Job, _ u: VP8Unit) {
        let mask = j.look.isWhole ? ~7 : ~0
        if u.kind != .split {
            piece(j, u.from, 0, 0, 0, 16, Int(u.motion.x), Int(u.motion.y))
            // Half of it, away from zero.
            let mx = Int(u.motion.x), my = Int(u.motion.y), cx = (mx + (mx < 0 ? -1 : 1)) / 2 & mask, cy = (my + (my < 0 ? -1 : 1)) / 2 & mask
            piece(j, u.from, 1, 0, 0, 8, cx, cy); piece(j, u.from, 2, 0, 0, 8, cx, cy)
            return
        }
        for q in 0..<4 {
            let i = (q & 1) * 2 + (q >> 1) * 8, a = u.motions[i], b = u.motions[i + 1], c = u.motions[i + 4], d = u.motions[i + 5], qx = (q & 1) * 8, qy = (q >> 1) * 8
            if a == b, a == c, a == d { piece(j, u.from, 0, qx, qy, 8, Int(a.x), Int(a.y)) } else {
                piece(j, u.from, 0, qx, qy, 4, Int(a.x), Int(a.y)); piece(j, u.from, 0, qx + 4, qy, 4, Int(b.x), Int(b.y))
                piece(j, u.from, 0, qx, qy + 4, 4, Int(c.x), Int(c.y)); piece(j, u.from, 0, qx + 4, qy + 4, 4, Int(d.x), Int(d.y))
            }
            let sx = Int(a.x) + Int(b.x) + Int(c.x) + Int(d.x), sy = Int(a.y) + Int(b.y) + Int(c.y) + Int(d.y)
            let cx = (sx + (sx < 0 ? -4 : 4)) / 8 & mask, cy = (sy + (sy < 0 ? -4 : 4)) / 8 & mask
            piece(j, u.from, 1, qx / 2, qy / 2, 4, cx, cy); piece(j, u.from, 2, qx / 2, qy / 2, 4, cx, cy)
        }
    }
    /// A square of `n` pixels of one plane, by eighths of a pixel.
    private mutating func piece(_ j: VP8Job, _ from: Int, _ plane: Int, _ dx: Int, _ dy: Int, _ n: Int, _ mx: Int, _ my: Int) {
        let l = layout, isColor = plane > 0, size = isColor ? 8 : 16, stride = isColor ? l.colorStride : l.stride, px = x &* size &+ dx, py = y &* size &+ dy
        // Farther outside than this, all pixels are the same.
        let sx = min(max(px &+ mx &>> 3, isColor ? -10 : -20), (isColor ? l.width / 2 : l.width) &+ (isColor ? 1 : 3)), sy = min(max(py &+ my &>> 3, isColor ? -10 : -20), (isColor ? l.height / 2 : l.height) &+ (isColor ? 1 : 3))
        let k = l.band((sy &+ n &+ 2) &* (isColor ? 2 : 1)), i = (from &- 1) &* l.count &+ k
        if pixels[i].isEmpty { pixels[i] = j.others[from - 1].band(k).bytes }
        let from = pixels[i]
        VP8Pixels.fetch(from.span.bytes, l.start(plane, k) &+ sy &* stride &+ sx, stride, taps[(j.look.isCoarse ? 8 : 0) &+ mx & 7], taps[(j.look.isCoarse ? 8 : 0) &+ my & 7], mx & 7 != 0, my & 7 != 0, n, &rows)
        if plane == 0 { Blocks.store(&rows, &planes.y, l.start &+ py &* stride &+ px, stride, n, n) }
        else if plane == 1 { Blocks.store(&rows, &planes.u, l.colorStart &+ py &* stride &+ px, stride, n, n) }
        else { Blocks.store(&rows, &planes.v, l.colorStart &+ py &* stride &+ px, stride, n, n) }
    }
}
