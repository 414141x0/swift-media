// Film/H264.swift
// Decodes films of ITU-T H.264, also called AVC.

import MediaBits

/// A picture that is kept because others are made from it, or because its time hasn't come.
private struct Kept {
    let frame: Frame, time: Int
    /// The number that says when it was decoded, and the one that it keeps for long if it has one.
    var number = 0, long: Int?
    var isReference = false, isWaiting = true
}

/// Finds out what there is to do for each picture, and in which order they are shown. `H264Maker` makes them.
struct H264Decoder: ~Copyable {
    private var films = [H264Film?](repeating: nil, count: 32), looks = [H264Look?](repeating: nil, count: 256)
    private var film: H264Film?
    private var kept: [Kept] = [], finished: [Picture] = [], jobs: [H264Job] = []
    // The picture that is decoded.
    private var part: H264Part?, parts: [H264Slice] = [], time = 0, order = 0, count: Int32 = 0
    // What the last ones had.
    private var highOrder = 0, lowOrder = 0, lastNumber = 0, lastOffset = 0, wasReset = false, lastReferenceNumber = 0
    private var isStarted = false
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
    mutating func end() { finish(); empty() }
    /// Forgets all pictures, to go on somewhere else.
    mutating func restart() { part = nil; parts = []; jobs = []; kept = []; finished = []; isStarted = false; highOrder = 0; lowOrder = 0; lastNumber = 0; lastOffset = 0 }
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
            let l = looks[p.look]!
            parts.append(H264Slice(unit: u, position: b.position, part: p, look: l, lists: lists(p)))
        case 9: finish()
        default: break
        }
    }
    private func isNew(_ a: H264Part, _ b: H264Part) -> Bool {
        a.frameNumber != b.frameNumber || a.look != b.look && looks[a.look]!.film != looks[b.look]!.film || a.isReference != b.isReference || a.isKey != b.isKey || a.keyNumber != b.keyNumber || a.orderLow != b.orderLow || a.orderDelta != b.orderDelta
    }

    private mutating func start(_ p: H264Part) throws(MediaError) {
        let f = films[looks[p.look]!.film]!
        if film != f { empty(); kept = [] }
        film = f
        let most = 1 << f.frameBits
        if p.isKey { if p.dropsKept { for i in kept.indices { kept[i].isWaiting = false } }; empty(); kept = [] }
        else if p.frameNumber != lastReferenceNumber, p.frameNumber != (lastReferenceNumber + 1) % most, !kept.isEmpty {
            // Pictures that are missing on purpose, or lost: the nearest one takes their place.
            let missing = (p.frameNumber - lastReferenceNumber - 1 + most) % most
            var n = (p.frameNumber - min(missing, f.references) + most) % most
            while n != p.frameNumber {
                if let last = kept.last(where: { $0.isReference }) {
                    count += 1
                    let g = Frame(last.frame, number: count, order: last.frame.order)
                    slide(before: n)
                    kept.append(Kept(frame: g, time: 0, number: n, isReference: true, isWaiting: false))
                }
                n = (n + 1) % most
            }
        }
        part = p
        setOrder(p, f)
    }
    /// When the picture is shown, compared with others.
    private mutating func setOrder(_ p: H264Part, _ f: H264Film) {
        let most = 1 << f.frameBits
        if f.orderKind == 0 {
            if p.isKey { highOrder = 0; lowOrder = 0 }
            let n = 1 << f.orderBits
            var high = highOrder
            if p.orderLow < lowOrder, lowOrder - p.orderLow >= n / 2 { high += n } else if p.orderLow > lowOrder, p.orderLow - lowOrder > n / 2 { high -= n }
            order = high + p.orderLow + min(0, p.orderDelta[0])
            if p.isReference { highOrder = high; lowOrder = p.orderLow }
            return
        }
        let offset = p.isKey ? 0 : (wasReset ? 0 : lastOffset) + ((wasReset ? 0 : lastNumber) > p.frameNumber ? most : 0)
        if f.orderKind == 2 { order = p.isKey ? 0 : 2 * (offset + p.frameNumber) - (p.isReference ? 0 : 1) }
        else {
            var n = f.offsets.isEmpty ? 0 : offset + p.frameNumber
            if !p.isReference, n > 0 { n -= 1 }
            var expected = 0
            if n > 0 { let k = (n - 1) / f.offsets.count, i = (n - 1) % f.offsets.count; expected = k * f.offsets.reduce(0, +) + f.offsets[0...i].reduce(0, +) }
            if !p.isReference { expected += f.plainOffset }
            order = expected + p.orderDelta[0] + min(0, f.lowerOffset + p.orderDelta[1])
        }
        lastOffset = offset
    }

    /// The pictures that a part can be made from, the nearest first.
    private func lists(_ p: H264Part) -> [[Reference]] {
        if p.kind == .whole { return [[], []] }
        let most = 1 << film!.frameBits, long = kept.filter { $0.isReference && $0.long != nil }.sorted { $0.long! < $1.long! }
        func age(_ k: Kept) -> Int { k.number > p.frameNumber ? k.number - most : k.number }
        let short = kept.filter { $0.isReference && $0.long == nil }
        var all: [[Kept]] = [[], []]
        if p.kind == .one { all[0] = short.sorted { age($0) > age($1) } + long }
        else {
            let before = short.filter { $0.frame.order < order }.sorted { $0.frame.order > $1.frame.order }, after = short.filter { $0.frame.order >= order }.sorted { $0.frame.order < $1.frame.order }
            all = [before + after + long, after + before + long]
            if all[1].count > 1, all[0].map({ $0.frame.number }) == all[1].map({ $0.frame.number }) { all[1].swapAt(0, 1) }
        }
        for l in 0..<(p.kind == .two ? 2 : 1) {
            let n = p.counts[l]
            if all[l].count > n { all[l].removeLast(all[l].count - n) }
            var at = 0, guess = p.frameNumber
            for c in p.changes[l] {
                var found: Kept?
                if c.kind == 2 { found = long.first { $0.long == c.value } } else {
                    guess += c.kind == 0 ? -(c.value + 1) : c.value + 1
                    if guess < 0 { guess += most } else if guess >= most { guess -= most }
                    let wanted = guess > p.frameNumber ? guess - most : guess
                    found = short.first { age($0) == wanted }
                }
                guard let found, at < n else { continue }
                all[l].insert(found, at: min(at, all[l].count))
                at += 1
                var i = at
                while i < all[l].count { if all[l][i].frame.number == found.frame.number { all[l].remove(at: i) } else { i += 1 } }
                if all[l].count > n { all[l].removeLast() }
            }
            // Where one is missing, the first stands in for it.
            if let first = all[l].first ?? kept.last { while all[l].count < n { all[l].append(first) } }
        }
        return all.map { $0.map { Reference(frame: $0.frame, isLong: $0.long != nil) } }
    }

    /// Makes room for one more.
    private mutating func slide(before now: Int) {
        let n = kept.count { $0.isReference }
        if n >= max(film!.references, 1) {
            let most = 1 << film!.frameBits
            if let i = kept.indices.filter({ kept[$0].isReference && kept[$0].long == nil }).min(by: { a, b in
                (kept[a].number > now ? kept[a].number - most : kept[a].number) < (kept[b].number > now ? kept[b].number - most : kept[b].number)
            }) { kept[i].isReference = false }
        }
        kept.removeAll { !$0.isReference && !$0.isWaiting }
    }

    /// The picture is complete.
    private mutating func finish() {
        guard let p = part, let f = film else { return }
        part = nil
        count += 1
        var long: Int?, isReset = false
        if p.isReference, !p.isKey, !p.marks.isEmpty {
            let most = 1 << f.frameBits
            func find(_ d: Int) -> Int? { let n = (p.frameNumber - (d + 1) + most) % most; return kept.firstIndex { $0.isReference && $0.long == nil && $0.number == n } }
            for m in p.marks {
                switch m.kind {
                case 1: if let i = find(m.a) { kept[i].isReference = false }
                case 2: if let i = kept.firstIndex(where: { $0.isReference && $0.long == m.a }) { kept[i].isReference = false; kept[i].long = nil }
                case 3:
                    for i in kept.indices where kept[i].long == m.b { kept[i].isReference = false; kept[i].long = nil }
                    if let i = find(m.a) { kept[i].long = m.b }
                case 4: for i in kept.indices where kept[i].long ?? -1 >= m.a { kept[i].isReference = false; kept[i].long = nil }
                case 5: for i in kept.indices { kept[i].isReference = false; kept[i].long = nil }; isReset = true
                case 6: for i in kept.indices where kept[i].long == m.a { kept[i].isReference = false; kept[i].long = nil }; long = m.a
                default: break
                }
            }
            kept.removeAll { !$0.isReference && !$0.isWaiting }
        } else if p.isReference, !p.isKey { slide(before: p.frameNumber) }
        if p.isKey, p.isLongKey { long = 0 }
        let orderThen = order
        if isReset { empty(); order = 0; highOrder = 0; lowOrder = 0 }
        let frame = Frame(f.layout, number: count, order: order)
        jobs.append(H264Job(film: f, frame: frame, order: orderThen, isReference: p.isReference, parts: parts))
        parts = []
        kept.append(Kept(frame: frame, time: time, number: isReset ? 0 : p.frameNumber, long: long, isReference: p.isReference))
        lastNumber = p.frameNumber; wasReset = isReset
        if p.isReference { lastReferenceNumber = isReset ? 0 : p.frameNumber }
        while kept.count(where: { $0.isWaiting }) > f.delay ?? 16 { show() }
    }
    /// Shows the picture that comes first.
    private mutating func show() {
        guard let f = film, let i = kept.indices.filter({ kept[$0].isWaiting }).min(by: { kept[$0].frame.order < kept[$1].frame.order }) else { return }
        kept[i].isWaiting = false
        let k = kept[i]
        finished.append(Picture(width: k.frame.layout.width - 2 * (f.crop.left + f.crop.right), height: k.frame.layout.height - 2 * (f.crop.top + f.crop.bottom), time: k.time, colors: f.colors, bits: 8, colorBits: 8, frame: k.frame, left: 2 * f.crop.left, top: 2 * f.crop.top))
        if !k.isReference { kept.remove(at: i) }
    }
    private mutating func empty() { while kept.contains(where: { $0.isWaiting }) { show() } }
}
