// Film/H264.swift
// Decodes films of ITU-T H.264, also called AVC.

import MediaBits

/// A picture that is kept because others are made from it, or because its time hasn't come.
///
/// Films can take a picture as two halves, each with every other line. Others can be made from either of them, so all is said for each: 1 stands
/// for the upper half, 2 for the lower one, and 3 for both, which is also what pictures have that aren't cut.
private struct Kept {
    /// The whole picture, once it is there, and its halves.
    var frame: Frame?, halves = InlineArray<2, Frame?>(repeating: nil)
    let time: Int
    /// The number that says when it was decoded, and the one that it keeps for long if it has one.
    var number = 0, long: Int?
    /// Of which halves others can be made, and which of those are kept for long.
    var short = 0, far = 0
    var isWaiting = true
    var isReference: Bool { short | far != 0 }
    var order: Int { frame?.order ?? halves[0]?.order ?? halves[1]?.order ?? 0 }
    /// Nobody makes others of these halves any more.
    mutating func drop(_ which: Int = 3) { short &= ~which; far &= ~which; if far == 0 { long = nil } }
}

/// Finds out what there is to do for each picture, and in which order they are shown. `H264Maker` makes them.
struct H264Decoder: ~Copyable {
    private var films = [H264Film?](repeating: nil, count: 32), looks = [H264Look?](repeating: nil, count: 256)
    private var film: H264Film?
    private var kept: [Kept] = [], finished: [Picture] = [], jobs: [H264Job] = []
    // The picture that is decoded.
    private var part: H264Part?, parts: [H264Slice] = [], time = 0, orders = SIMD2(0, 0), count: Int32 = 0
    /// The first half of a picture whose second one may follow.
    private var half: (pass: H264Pass, number: Int, frame: Int32)?, isSecond = false
    // What the last ones had.
    private var highOrder = 0, lowOrder = 0, lastNumber = 0, lastOffset = 0, wasReset = false, lastReferenceNumber = 0
    private var isStarted = false, isMisread = false
    /// How many bytes say how long a unit is, or 0 if they begin with three bytes.
    var lengthSize = 0

    init() {}
    /// - Parameter d: What an MP4 file says about how a film is coded.
    init(configuration d: RawSpan) throws(MediaError) {
        guard d.byteCount > 6 else { throw .short }
        lengthSize = Int(d.load(fromByteOffset: 4, as: UInt8.self) & 3) + 1
        var i = 5
        for k in 0..<2 {
            guard i < d.byteCount else { return }
            let n = Int(d.load(fromByteOffset: i, as: UInt8.self)) & (k == 0 ? 31 : 255)
            i += 1
            for _ in 0..<n {
                guard i + 2 <= d.byteCount else { throw .short }
                let l = Int(d.load(fromByteOffset: i, as: UInt16.self, .bigEndian))
                guard l > 0, i + 2 + l <= d.byteCount else { throw .short }
                try take(Unit(d.extracting(i + 2..<i + 2 + l), skip: 1))
                i += 2 + l
            }
        }
    }

    /// Decodes data with one picture, or more. Those whose time has come can be taken with `next()`.
    mutating func decode(_ d: RawSpan, time: Int) throws(MediaError) {
        self.time = time
        for r in Unit.ranges(d, size: lengthSize) { try take(Unit(d.extracting(r), skip: 1)) }
        // A container gives whole pictures.
        if lengthSize > 0 { finish() }
    }
    /// Decodes a single unit. Whether a picture is complete shows when the next one begins.
    mutating func decode(unit d: RawSpan, time: Int) throws(MediaError) { self.time = time; try take(Unit(d, skip: 1)) }
    /// Says that nothing follows.
    mutating func end() { finish(); close(); empty() }
    /// Forgets all pictures, to go on somewhere else.
    mutating func restart() { part = nil; half = nil; parts = []; jobs = []; kept = []; finished = []; isStarted = false; highOrder = 0; lowOrder = 0; lastNumber = 0; lastOffset = 0 }
    /// The next picture that is shown. It may still have to be made.
    mutating func next() -> Picture? { finished.isEmpty ? nil : finished.removeFirst() }
    /// The next one to make. Each can need all that came before.
    mutating func nextJob() -> H264Job? { jobs.isEmpty ? nil : jobs.removeFirst() }

    private mutating func take(_ u: Unit) throws(MediaError) {
        switch u.head & 31 {
        case 7: let f = try H264Film(u.data); finish(); if f.number < 32 { films[f.number] = f }
        case 8: let l = try H264Look(u.data, films); finish(); looks[l.number] = l
        case 1, 5:
            var b = FilmBits(u.data)
            let p = try H264Part(&b, u.head, films, looks)
            // A second copy of what is there already.
            if p.repeated > 0 { return }
            // Nothing can be shown before a picture that needs no others.
            if !isStarted { if p.kind != .whole && !p.isKey { return }; isStarted = true }
            if let q = part, isNew(p, q) { finish() }
            if part == nil { try start(p) } else { part!.marks = p.marks }
            var l = looks[p.look]!
            l.isMisread = isMisread
            parts.append(H264Slice(unit: u, position: b.position, part: p, look: l, lists: lists(p)))
        case 6: if let v = Self.version(u.data) { isMisread = v < 151 }
        case 9: finish()
        default: break
        }
    }
    /// Which version of x264 made the film, if it says so. Early ones had their own idea of films with as many colours as pixels.
    private static func version(_ d: [UInt8]) -> Int? {
        let name: [UInt8] = Array("x264 - core ".utf8)
        guard d.count > 32, d[0] == 5, let i = (17..<24).first(where: { d[$0..<$0 + name.count].elementsEqual(name) }) else { return nil }
        return d[(i + name.count)...].prefix { 48..<58 ~= $0 }.reduce(0) { $0 * 10 + Int($1) - 48 }
    }
    private func isNew(_ a: H264Part, _ b: H264Part) -> Bool {
        a.frameNumber != b.frameNumber || a.look != b.look && looks[a.look]!.film != looks[b.look]!.film || a.isReference != b.isReference || a.isKey != b.isKey || a.keyNumber != b.keyNumber || a.isHalf != b.isHalf || a.isLower != b.isLower || a.orderLow != b.orderLow || a.orderDelta != b.orderDelta
    }

    private mutating func start(_ p: H264Part) throws(MediaError) {
        let f = films[looks[p.look]!.film]!
        isSecond = false
        if let h = half {
            isSecond = p.isHalf && p.isLower != h.pass.part.isLower && p.frameNumber == h.number && !p.isKey && film == f
            if !isSecond { close() }
        }
        if film != f { empty(); kept = [] }
        film = f
        let most = 1 << f.frameBits
        if p.isKey { if p.dropsKept { for i in kept.indices { kept[i].isWaiting = false } }; empty(); kept = [] }
        else if !isSecond, p.frameNumber != lastReferenceNumber, p.frameNumber != (lastReferenceNumber + 1) % most, !kept.isEmpty {
            // Pictures that are missing on purpose, or lost: the nearest one takes their place.
            let missing = (p.frameNumber - lastReferenceNumber - 1 + most) % most
            var n = (p.frameNumber - min(missing, f.references) + most) % most
            while n != p.frameNumber {
                if let last = kept.last(where: { $0.isReference && $0.frame != nil }), let old = last.frame {
                    let g = copy(old)
                    slide(before: n)
                    kept.append(Kept(frame: g, halves: [g.halves.first, g.halves.last], time: 0, number: n, short: 3, isWaiting: false))
                }
                n = (n + 1) % most
            }
        }
        part = p
        setOrder(p, f)
    }
    /// Another picture that looks the same.
    private mutating func copy(_ f: Frame) -> Frame {
        count += 1
        return Frame(f, number: count * 4 + 3, order: f.order, halves: f.halves.enumerated().map { Frame($1, number: count * 4 + 1 + Int32($0), order: $1.order) })
    }
    /// When both halves of the picture are shown, compared with others. If only one is coded, only that has a meaning.
    private mutating func setOrder(_ p: H264Part, _ f: H264Film) {
        let most = 1 << f.frameBits
        if f.orderKind == 0 {
            if p.isKey { highOrder = 0; lowOrder = 0 }
            let n = 1 << f.orderBits
            var high = highOrder
            if p.orderLow < lowOrder, lowOrder - p.orderLow >= n / 2 { high += n } else if p.orderLow > lowOrder, p.orderLow - lowOrder > n / 2 { high -= n }
            orders = SIMD2(high + p.orderLow, high + p.orderLow + p.orderDelta[0])
            if p.isReference { highOrder = high; lowOrder = p.orderLow }
            return
        }
        let offset = p.isKey ? 0 : (wasReset ? 0 : lastOffset) + ((wasReset ? 0 : lastNumber) > p.frameNumber ? most : 0)
        if f.orderKind == 2 { orders = SIMD2(repeating: p.isKey ? 0 : 2 * (offset + p.frameNumber) - (p.isReference ? 0 : 1)) }
        else {
            var n = f.offsets.isEmpty ? 0 : offset + p.frameNumber
            if !p.isReference, n > 0 { n -= 1 }
            var expected = 0
            if n > 0 { let k = (n - 1) / f.offsets.count, i = (n - 1) % f.offsets.count; expected = k * f.offsets.reduce(0, +) + f.offsets[0...i].reduce(0, +) }
            if !p.isReference { expected += f.plainOffset }
            orders = SIMD2(expected + p.orderDelta[0], expected + p.orderDelta[0] + f.lowerOffset + p.orderDelta[1])
        }
        lastOffset = offset
    }

    /// The pictures that a part can be made from, the nearest first.
    private func lists(_ p: H264Part) -> [[Reference]] {
        if p.kind == .whole { return [[], []] }
        let most = 1 << film!.frameBits, order = p.isHalf ? orders[p.isLower ? 1 : 0] : min(orders[0], orders[1]), own = p.isHalf ? p.isLower ? 2 : 1 : 3
        func age(_ k: Kept) -> Int { k.number > p.frameNumber ? k.number - most : k.number }
        /// A picture or a half of it.
        func reference(_ k: Kept, _ which: Int, isLong: Bool) -> Reference? {
            if which == 3 { return k.frame.map { Reference(frame: $0, isLong: isLong, whole: $0) } }
            return k.halves[which - 1].map { Reference(frame: $0, isLong: isLong, whole: k.frame, half: which - 1) }
        }
        /// Whole pictures as they come, or halves by turns, beginning with one like that which is made.
        func all(_ frames: [Kept], isLong: Bool) -> [Reference] {
            func has(_ k: Kept, _ which: Int) -> Bool { (isLong ? k.far : k.short) & which == which }
            if !p.isHalf { return frames.compactMap { has($0, 3) ? reference($0, 3, isLong: isLong) : nil } }
            var out: [Reference] = [], i = SIMD2(0, 0)
            while true {
                for k in 0..<2 {
                    while i[k] < frames.count, !has(frames[i[k]], k == 0 ? own : 3 - own) { i[k] += 1 }
                    if i[k] < frames.count { if let r = reference(frames[i[k]], k == 0 ? own : 3 - own, isLong: isLong) { out.append(r) }; i[k] += 1 }
                }
                if i[0] >= frames.count, i[1] >= frames.count { return out }
            }
        }
        let short = kept.filter { $0.short != 0 }, long = all(kept.filter { $0.far != 0 }.sorted { $0.long ?? 0 < $1.long ?? 0 }, isLong: true)
        var lists: [[Reference]] = [[], []]
        if p.kind == .one { lists[0] = all(short.sorted { age($0) > age($1) }, isLong: false) + long }
        else {
            let before = short.filter { $0.order <= order }.sorted { $0.order > $1.order }, after = short.filter { $0.order > order }.sorted { $0.order < $1.order }
            lists = [all(before + after, isLong: false) + long, all(after + before, isLong: false) + long]
            if lists[1].count > 1, lists[0].map({ $0.frame.number }) == lists[1].map({ $0.frame.number }) { lists[1].swapAt(0, 1) }
        }
        // Halves are counted one by one, those that are like the one that is made first.
        let numbers = p.isHalf ? 2 * most : most, now = p.isHalf ? 2 * p.frameNumber + 1 : p.frameNumber
        for l in 0..<(p.kind == .two ? 2 : 1) {
            let n = p.counts[l]
            if lists[l].count > n { lists[l].removeLast(lists[l].count - n) }
            var at = 0, guess = now
            for c in p.changes[l] {
                var found: Reference?
                if c.kind == 2 {
                    let which = !p.isHalf ? 3 : c.value & 1 == 1 ? own : 3 - own
                    found = kept.first { $0.far & which == which && $0.long == (p.isHalf ? c.value >> 1 : c.value) }.flatMap { reference($0, which, isLong: true) }
                } else {
                    guess += c.kind == 0 ? -(c.value + 1) : c.value + 1
                    if guess < 0 { guess += numbers } else if guess >= numbers { guess -= numbers }
                    let wanted = guess > now ? guess - numbers : guess, which = !p.isHalf ? 3 : wanted & 1 == 1 ? own : 3 - own
                    found = short.first { $0.short & which == which && age($0) == (p.isHalf ? wanted >> 1 : wanted) }.flatMap { reference($0, which, isLong: false) }
                }
                guard let found, at < n else { continue }
                lists[l].insert(found, at: min(at, lists[l].count))
                at += 1
                var i = at
                while i < lists[l].count { if lists[l][i].frame.number == found.frame.number { lists[l].remove(at: i) } else { i += 1 } }
                if lists[l].count > n { lists[l].removeLast() }
            }
            // Where one is missing, the first stands in for it.
            if let first = lists[l].first ?? kept.last(where: { !p.isHalf ? $0.frame != nil : $0.halves[own - 1] != nil }).flatMap({ reference($0, own, isLong: false) }) {
                while lists[l].count < n { lists[l].append(first) }
            }
        }
        return lists
    }

    /// Makes room for one more.
    private mutating func slide(before now: Int) {
        let n = kept.count { $0.isReference }
        if n >= max(film!.references, 1) {
            let most = 1 << film!.frameBits
            if let i = kept.indices.filter({ kept[$0].short != 0 }).min(by: { a, b in
                (kept[a].number > now ? kept[a].number - most : kept[a].number) < (kept[b].number > now ? kept[b].number - most : kept[b].number)
            }) { kept[i].short = 0 }
        }
        kept.removeAll { !$0.isReference && !$0.isWaiting }
    }

    /// The picture, or a half of one, is complete.
    private mutating func finish() {
        guard let p = part, let f = film else { return }
        part = nil
        let which = p.isHalf ? p.isLower ? 2 : 1 : 3
        var long: Int?, isReset = false
        if p.isReference, !p.isKey, !p.marks.isEmpty {
            let most = 1 << f.frameBits
            /// The one with a number, and which half of it is meant.
            func find(_ d: Int) -> (Int, Int)? {
                let wanted = (p.isHalf ? 2 * p.frameNumber + 1 : p.frameNumber) - (d + 1), number = ((p.isHalf ? wanted >> 1 : wanted) + most) % most
                let w = !p.isHalf ? 3 : wanted & 1 == 1 ? which : 3 - which
                return kept.firstIndex { $0.short & w == w && $0.number == number }.map { ($0, w) }
            }
            func isOwn(_ i: Int) -> Bool { isSecond && i == kept.count - 1 }
            for m in p.marks {
                switch m.kind {
                case 1: if let (i, w) = find(m.a) { kept[i].short &= ~w }
                case 2:
                    let w = !p.isHalf ? 3 : m.a & 1 == 1 ? which : 3 - which
                    if let i = kept.firstIndex(where: { $0.far & w == w && $0.long == (p.isHalf ? m.a >> 1 : m.a) }) { kept[i].far &= ~w; if kept[i].far == 0 { kept[i].long = nil } }
                case 3:
                    let found = find(m.a)
                    for i in kept.indices where kept[i].long == m.b && i != found?.0 { kept[i].far = 0; kept[i].long = nil }
                    if let (i, w) = found { kept[i].short &= ~w; kept[i].far |= w; kept[i].long = m.b }
                case 4: for i in kept.indices where kept[i].long ?? -1 >= m.a { kept[i].far = 0; kept[i].long = nil }
                case 5: for i in kept.indices { kept[i].drop() }; isReset = true
                case 6: for i in kept.indices where kept[i].long == m.a && !isOwn(i) { kept[i].far = 0; kept[i].long = nil }; long = m.a
                default: break
                }
            }
            // The first half stays until the second is there.
            let own = isSecond ? kept.popLast() : nil
            kept.removeAll { !$0.isReference && !$0.isWaiting }
            if let own { kept.append(own) }
        } else if p.isReference, !p.isKey, !isSecond || kept[kept.count - 1].short == 0 {
            let own = isSecond ? kept.popLast() : nil
            slide(before: p.frameNumber)
            if let own { kept.append(own) }
        }
        if p.isKey, p.isLongKey { long = 0 }
        let first = p.isHalf ? orders[which - 1] : min(orders[0], orders[1]), then = p.isHalf ? SIMD2(repeating: first) : orders
        if isReset {
            let own = isSecond ? kept.popLast() : nil
            empty(); orders = SIMD2(orders[0] - first, orders[1] - first); highOrder = 0; lowOrder = p.isLower ? 0 : orders[0]
            if let own { kept.append(own) }
        }
        let pass = H264Pass(half: p.isHalf ? which - 1 : nil, orders: SIMD3(first, then[0], then[1]), isReference: p.isReference, part: p, parts: parts)
        parts = []
        lastNumber = p.frameNumber; wasReset = isReset
        if p.isReference { lastReferenceNumber = isReset ? 0 : p.frameNumber }
        if !isSecond { count += 1 }
        let id = count * 4 + 3
        if p.isHalf {
            let g = Frame(f.halfLayout, number: id - 3 + Int32(which), order: orders[which - 1], isHalf: true)
            if !isSecond { kept.append(Kept(time: time, number: isReset ? 0 : p.frameNumber)) }
            let i = kept.count - 1
            kept[i].halves[which - 1] = g
            if p.isReference { if let long { kept[i].far |= which; kept[i].long = long } else { kept[i].short |= which } }
            if !isSecond { half = (pass, p.frameNumber, id); return }
            complete(with: pass)
        } else {
            let halves = f.isMixed ? (0..<2).map { Frame(f.halfLayout, number: id - 2 + Int32($0), order: orders[$0]) } : []
            let frame = Frame(f.layout, number: id, order: min(orders[0], orders[1]), halves: halves)
            jobs.append(H264Job(film: f, frame: frame, passes: [pass]))
            kept.append(Kept(frame: frame, halves: [halves.first, halves.last], time: time, number: isReset ? 0 : p.frameNumber, long: long, short: p.isReference && long == nil ? 3 : 0, far: p.isReference && long != nil ? 3 : 0))
        }
        while kept.count(where: { $0.isWaiting }) > f.delay ?? 16 { show() }
    }
    /// The second half of a picture never came. Its lines are those of the first.
    private mutating func close() {
        guard half != nil else { return }
        complete(with: nil)
        while kept.count(where: { $0.isWaiting }) > film?.delay ?? 16 { show() }
    }
    /// Makes one picture of two halves.
    private mutating func complete(with second: H264Pass?) {
        guard let h = half, let f = film, let i = kept.indices.last else { return }
        half = nil
        let there = kept[i].halves[h.pass.half ?? 0]!, k = 1 - (h.pass.half ?? 0), order = there.order
        let other = kept[i].halves[k] ?? Frame(there, number: h.frame - 2 + Int32(k), order: order)
        kept[i].halves[k] = other
        let frame = Frame(f.layout, number: h.frame, order: min(order, other.order), halves: k == 1 ? [there, other] : [other, there], isHalf: true)
        kept[i].frame = frame
        jobs.append(H264Job(film: f, frame: frame, passes: [h.pass] + (second.map { [$0] } ?? [])))
    }
    /// Shows the picture that comes first.
    private mutating func show() {
        guard let f = film, let i = kept.indices.filter({ kept[$0].isWaiting }).min(by: { kept[$0].order < kept[$1].order }) else { return }
        kept[i].isWaiting = false
        let k = kept[i]
        guard let frame = k.frame else { return }
        finished.append(Picture(width: frame.layout.width - f.crop.left - f.crop.right, height: frame.layout.height - f.crop.top - f.crop.bottom, time: k.time, colors: f.colors, bits: f.bits.x, colorBits: f.bits.y, frame: frame, left: f.crop.left, top: f.crop.top))
        if !k.isReference { kept.remove(at: i) }
    }
    private mutating func empty() { while kept.contains(where: { $0.isWaiting }) { show() } }
}
