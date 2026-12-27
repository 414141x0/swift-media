// Film/HEVC.swift
// Decodes films of ITU-T H.265, also called HEVC.

import MediaBits

/// A picture that is kept because others are made from it, or because its time hasn't come.
private struct WideKept {
    let frame: Frame, time: Int, number: Int8, crop: (left: Int, right: Int, top: Int, bottom: Int), colors: PictureColors, bits: SIMD2<Int>
    var isReference = true, isLong = false, isWaiting: Bool
}

/// Finds out what there is to do for each picture, and in which order they are shown. `HEVCMaker` makes them.
struct HEVCDecoder: ~Copyable {
    private var films = [HEVCFilm?](repeating: nil, count: 16), looks = [HEVCLook?](repeating: nil, count: 64)
    private var film: HEVCFilm?, filmNumber = 0, filmData: [Int: [UInt8]] = [:], startedData: [UInt8] = []
    private var kept: [WideKept] = [], finished: [Picture] = [], jobs: [HEVCJob] = []
    // The picture that is decoded.
    private var part: HEVCPart?, parts: [HEVCSlice] = [], count: Int32 = 0, time = 0, order = 0, tiles: (columns: [Int], rows: [Int]) = ([], []), isShown = true
    /// Which pictures it can be made from: earlier, later, and kept for long.
    private var before: [WideReference] = [], after: [WideReference] = [], long: [WideReference] = []
    // What the last ones had.
    private var lastOrder = 0, isBeginning = true, skipsLeading = false
    var lengthSize = 0

    /// What the film says of its colours.
    var colors: PictureColors? { films.lazy.compactMap { $0?.colors }.first }

    init() {}
    /// - Parameter d: What an MP4 file says about how a film is coded.
    init(configuration d: RawSpan) throws(MediaError) {
        guard d.byteCount > 22 else { throw .short }
        lengthSize = Int(d.load(fromByteOffset: 21, as: UInt8.self) & 3) + 1
        var i = 23
        for _ in 0..<d.load(fromByteOffset: 22, as: UInt8.self) {
            guard i + 3 <= d.byteCount else { throw .short }
            let n = Int(d.load(fromByteOffset: i + 1, as: UInt16.self, .bigEndian))
            i += 3
            for _ in 0..<n {
                guard i + 2 <= d.byteCount else { throw .short }
                let l = Int(d.load(fromByteOffset: i, as: UInt16.self, .bigEndian))
                guard l > 2, i + 2 + l <= d.byteCount else { throw .short }
                try take(Unit(d.extracting(i + 2..<i + 2 + l), skip: 2))
                i += 2 + l
            }
        }
    }

    mutating func decode(_ d: RawSpan, time: Int) throws(MediaError) {
        self.time = time
        for r in Unit.ranges(d, size: lengthSize) where r.count > 1 { try take(Unit(d.extracting(r), skip: 2)) }
        if lengthSize > 0 { finish() }
    }
    mutating func decode(unit d: RawSpan, time: Int) throws(MediaError) { self.time = time; if d.byteCount > 1 { try take(Unit(d, skip: 2)) } }
    mutating func end() { finish(); empty() }
    mutating func restart() { part = nil; parts = []; jobs = []; kept = []; finished = []; isBeginning = true }
    /// The next picture that is shown. It may still have to be made.
    mutating func next() -> Picture? { finished.isEmpty ? nil : finished.removeFirst() }
    /// The next one to make. Each can need all that came before.
    mutating func nextJob() -> HEVCJob? { jobs.isEmpty ? nil : jobs.removeFirst() }

    private mutating func take(_ u: Unit) throws(MediaError) {
        let type = u.head >> 9 & 63
        // Whatever isn't in the first layer is for other films, such as those for two eyes.
        if u.head >> 3 & 63 > 0 { return }
        switch type {
        case 33: finish(); let f = try HEVCFilm(u.data); films[f.number] = f; filmData[f.number] = u.data
        case 34: finish(); let l = try HEVCLook(u.data); looks[l.number] = l
        case 36, 37: finish(); isBeginning = true
        case 35: finish()
        case 0...9, 16...21:
            var b = FilmBits(u.data)
            if u.data.first ?? 0 >= 128 { finish() }
            let p = try HEVCPart(&b, type, films, looks, part)
            if p.isFirst { guard try start(p, type, u.head & 7 - 1) else { return } }
            guard part != nil, let l = looks[p.look], filmData[l.film] == startedData else { return }
            part = p
            parts.append(HEVCSlice(data: u.data, position: b.position, part: p, look: l, lists: lists(p)))
        default: break
        }
    }

    /// Begins a picture. Returns false if it is left out.
    private mutating func start(_ p: HEVCPart, _ type: Int, _ layer: Int) throws(MediaError) -> Bool {
        let l = looks[p.look]!, f = films[l.film]!, isKey = 16...23 ~= type
        if isBeginning, !isKey { return false }
        let isFresh = isKey && (type < 21 || isBeginning)
        if isKey { skipsLeading = isFresh && type >= 16 && (type == 21 || type < 19) }
        // Pictures that are shown before the one at which this began may need others that aren't there.
        if type == 8 || type == 9, skipsLeading { return false }
        let most = 1 << f.orderBits
        var high = 0
        if !isFresh { let low = lastOrder & (most - 1); high = lastOrder - low; if p.orderLow < low, low - p.orderLow >= most / 2 { high += most } else if p.orderLow > low, p.orderLow - low > most / 2 { high -= most } }
        order = type == 19 || type == 20 ? 0 : high + p.orderLow
        if layer == 0, !(6...9 ~= type), !(type < 16 && type & 1 == 0) { lastOrder = order }
        if isFresh {
            if p.dropsKept || type == 21 { for i in kept.indices { kept[i].isWaiting = false } }
            empty(); kept = []
        }
        isBeginning = false
        if film == nil || filmData[l.film]! != startedData {
            // Pictures of another film are of no use for this one.
            if !isFresh { empty(); kept = [] }
            film = f; filmNumber += 1; startedData = filmData[l.film]!
        }
        tiles = try l.tiles(f.wide, f.high)
        isShown = p.isShown
        findPictures(p, f)
        kept.removeAll { !$0.isReference && !$0.isWaiting }
        while kept.count(where: { $0.isWaiting }) > f.delay || kept.count >= f.room && kept.contains(where: { $0.isWaiting }) { show() }
        part = p
        return true
    }
    /// Finds the pictures that this one and later ones are made from. All others are done with.
    private mutating func findPictures(_ p: HEVCPart, _ f: HEVCFilm) {
        for i in kept.indices { kept[i].isReference = false }
        let most = 1 << f.orderBits
        func find(_ order: Int, isWhole: Bool = true, isLong: Bool, isUsed: Bool) -> WideReference? {
            let i = kept.firstIndex { isWhole ? $0.frame.order == order : $0.frame.order & (most - 1) == order }
            if let i { kept[i].isReference = true; kept[i].isLong = isLong; return WideReference(frame: kept[i].frame, order: kept[i].frame.order, isLong: isLong, number: kept[i].number) }
            guard isUsed else { return nil }
            // One that is missing is grey.
            let l = f.layout, g = Frame(l, number: 0, order: order)
            for k in 0..<l.count { let n = l.size(k) / 3; g.add(Band(wide: [UInt16](repeating: 1 << UInt16(f.bits - 1), count: 2 * n) + [UInt16](repeating: 1 << UInt16(f.colorBits - 1), count: n + 16))) }
            let n = freeNumber()
            kept.append(WideKept(frame: g, time: 0, number: n, crop: f.crop, colors: f.colors, bits: SIMD2(f.bits, f.colorBits), isLong: isLong, isWaiting: false))
            return WideReference(frame: g, order: order, isLong: isLong, number: n)
        }
        long = []; before = []; after = []
        for s in p.far { if let r = find(s.isWhole ? order + s.order : s.order, isWhole: s.isWhole, isLong: true, isUsed: s.isUsed), s.isUsed { long.append(r) } }
        for s in p.near.before { if let r = find(order + s.order, isLong: false, isUsed: s.isUsed), s.isUsed { before.append(r) } }
        for s in p.near.after { if let r = find(order + s.order, isLong: false, isUsed: s.isUsed), s.isUsed { after.append(r) } }
    }
    private func freeNumber() -> Int8 { (0...127).first { n in !kept.contains { $0.number == n } } ?? 0 }

    /// The pictures that a part can be made from, the nearest first.
    private func lists(_ p: HEVCPart) -> [[WideReference]] {
        if p.kind == .whole || p.isContinued { return [[], []] }
        var all: [[WideReference]] = [[], []]
        for l in 0..<(p.kind == .two ? 2 : 1) {
            let turn = (l == 0 ? before + after : after + before) + long
            if turn.isEmpty { continue }
            all[l] = (0..<p.counts[l]).map { turn[p.changes[l].isEmpty ? $0 % turn.count : p.changes[l][$0]] }
        }
        return all
    }

    /// The picture is complete.
    private mutating func finish() {
        guard part != nil, let f = film else { return }
        part = nil
        count += 1
        let frame = Frame(f.layout, number: count, order: order)
        jobs.append(HEVCJob(film: f, filmNumber: filmNumber, frame: frame, order: order, tiles: tiles, parts: parts))
        parts = []
        kept.append(WideKept(frame: frame, time: time, number: freeNumber(), crop: f.crop, colors: f.colors, bits: SIMD2(f.bits, f.colorBits), isWaiting: isShown))
        while kept.count(where: { $0.isWaiting }) > f.delay { show() }
    }
    /// Shows the picture that comes first.
    private mutating func show() {
        guard let i = kept.indices.filter({ kept[$0].isWaiting }).min(by: { kept[$0].frame.order < kept[$1].frame.order }) else { return }
        kept[i].isWaiting = false
        let k = kept[i], l = k.frame.layout
        finished.append(Picture(width: l.width - k.crop.left - k.crop.right, height: l.height - k.crop.top - k.crop.bottom, time: k.time, colors: k.colors, bits: k.bits[0], colorBits: k.bits[1], frame: k.frame, left: k.crop.left, top: k.crop.top))
        if !k.isReference { kept.remove(at: i) }
    }
    private mutating func empty() { while kept.contains(where: { $0.isWaiting }) { show() } }
}
