// Film/VP8.swift
// Decodes films of the format VP8 (RFC 6386).

import MediaBits

/// All that is said about a picture before its units, with what earlier ones said and still counts.
struct VP8Look: Sendable {
    /// How coarse numbers are: averages and the rest, of small blocks, of the averages of all of them, and of colours.
    struct Steps: Sendable { var small = SIMD2<Int32>.zero, second = SIMD2<Int32>.zero, color = SIMD2<Int32>.zero }
    /// How likely everything is that films learn: the numbers of blocks, motion, and how units are filled.
    struct Odds: Sendable { var numbers = VP8Tables.tokens + [0, 0, 0, 0, 0, 0, 0, 0], motion = VP8Tables.motion, kinds = SIMD4<UInt8>(112, 86, 140, 37), colors = SIMD3<UInt8>(162, 101, 204) }

    var isKey = false
    /// Whether pixels between others are only the mean of the nearest, and whether colours are never between.
    var isCoarse = false, isWhole = false
    // Units can be in one of four segments, of which each has its own quality.
    var hasSegments = false, readsMap = false, areAbsolute = false, qualities = SIMD4<Int>.zero, strengths = SIMD4<Int>.zero, mapOdds = SIMD3<UInt8>(repeating: 255)
    // How much edges are softened, and how that depends on what a unit is made from and how.
    var isSimple = false, level = 0, sharpness = 0, hasChanges = false, forPictures = SIMD4<Int>.zero, forKinds = SIMD4<Int>.zero
    var steps = InlineArray<4, Steps>(repeating: Steps()), odds = Odds()
    var canSkip = false, skipOdds: UInt8 = 0, movedOdds: UInt8 = 0, lastOdds: UInt8 = 0, goldenOdds: UInt8 = 0
    /// Whether motion counts the other way: for the golden picture, which has the number 2, and the alternate one with 3.
    var isTurned = SIMD4<UInt8>.zero
    /// What is said about the units, and where that begins, and the parts with their numbers.
    var first = 0..<0, place = LikelyBits.Place(), parts: [Range<Int>] = []

    /// How much the edges of a unit are softened.
    func filter(segment: Int, from: Int, kind: VP8Unit.Kind, isInside: Bool) -> VP8Filter {
        if level == 0 { return VP8Filter(level: 0, sharpness: 0, isKey: isKey, isInside: false) }
        var l = level
        if hasSegments { l = min(max(areAbsolute ? strengths[segment] : l + strengths[segment], 0), 63) }
        if hasChanges {
            l += forPictures[from]
            switch kind { case .small: l += forKinds[0]; case .still: l += forKinds[1]; case .moved: l += forKinds[2]; case .split: l += forKinds[3]; default: break }
            l = min(max(l, 0), 63)
        }
        return VP8Filter(level: l, sharpness: sharpness, isKey: isKey, isInside: isInside)
    }
}

/// What there is to do for a picture.
struct VP8Job: Sendable {
    let look: VP8Look, data: [UInt8], frame: Frame, isReference: Bool
    /// The last picture, the golden and the alternate one.
    let others: [Frame]
    /// The picture that said in which segments units are, if this one doesn't.
    let map: Frame?
}

/// Finds out what there is to do for each picture. `VP8Maker` makes them.
struct VP8Decoder: ~Copyable {
    private var look = VP8Look(), others: [Frame] = [], map: Frame?, layout: PictureLayout?, width = 0, height = 0
    private var finished: [Picture] = [], jobs: [VP8Job] = [], count: Int32 = 0, last: Frame?

    init() {}
    mutating func restart() { others = []; map = nil; last = nil; finished = []; jobs = [] }
    /// The next picture that is shown. It may still have to be made.
    mutating func next() -> Picture? { finished.isEmpty ? nil : finished.removeFirst() }
    mutating func nextJob() -> VP8Job? { jobs.isEmpty ? nil : jobs.removeFirst() }

    private mutating func show(_ f: Frame, _ time: Int) {
        var c = PictureColors()
        // The only colours there are.
        c.primaries = 6; c.transfer = 6; c.matrix = 6
        last = f
        finished.append(Picture(width: width, height: height, time: time, colors: c, bits: 8, colorBits: 8, frame: f, left: 0, top: 0))
    }
    mutating func decode(_ data: [UInt8], _ r: Range<Int>, time: Int) throws(MediaError) {
        let d = data.span.bytes.extracting(r)
        // Nothing means that all stays as it is.
        if d.byteCount == 0 { if let last { show(last, time) }; return }
        guard d.byteCount > 3 else { throw .short }
        let head = Int(d.load(fromByteOffset: 0, as: UInt16.self, .littleEndian)) | Int(d.load(fromByteOffset: 2, as: UInt8.self)) << 16, isKey = head & 1 == 0, version = head >> 1 & 7
        if !isKey, others.isEmpty { return }
        guard version < 4 else { throw .unsupported }
        var l = look
        l.isKey = isKey; l.isCoarse = version > 0; l.isWhole = version == 3
        var at = 3
        if isKey {
            guard d.byteCount > 10, d.load(fromByteOffset: 3, as: UInt32.self, .littleEndian) & 0xFFFFFF == 0x2A019D else { throw .damaged }
            let w = Int(d.load(fromByteOffset: 6, as: UInt16.self, .littleEndian) & 0x3FFF), h = Int(d.load(fromByteOffset: 8, as: UInt16.self, .littleEndian) & 0x3FFF)
            let across = (w + 15) / 16, down = (h + 15) / 16
            // Every unit takes about an eighth of a bit at least. Broken films shouldn't cost time.
            guard w > 0, h > 0, across * down <= d.byteCount * 64 else { throw .damaged }
            width = w; height = h; at = 10
            if layout?.width != across * 16 || layout?.height != down * 16 { layout = PictureLayout(width: across * 16, height: down * 16) }
            l.hasSegments = false; l.areAbsolute = false; l.qualities = .zero; l.strengths = .zero; l.forPictures = .zero; l.forKinds = .zero; l.odds = VP8Look.Odds(); l.isTurned = .zero
            map = nil
        }
        let first = at..<at + head >> 5
        guard first.upperBound <= d.byteCount else { throw .short }
        var b = LikelyBits(d.extracting(first))
        if isKey { _ = b.number(2) }
        l.hasSegments = b.next(128); l.readsMap = false
        if l.hasSegments {
            l.readsMap = b.next(128)
            if b.next(128) {
                l.areAbsolute = b.next(128)
                for i in 0..<4 { l.qualities[i] = b.maybe(7) }
                for i in 0..<4 { l.strengths[i] = b.maybe(6) }
            }
            if l.readsMap { for i in 0..<3 { l.mapOdds[i] = b.next(128) ? UInt8(b.number(8)) : 255 } }
        }
        l.isSimple = b.next(128); l.level = b.number(6); l.sharpness = b.number(3)
        l.hasChanges = b.next(128)
        if l.hasChanges, b.next(128) {
            for i in 0..<4 where b.next(128) { l.forPictures[i] = b.signed(6) }
            for i in 0..<4 where b.next(128) { l.forKinds[i] = b.signed(6) }
        }
        let parts = 1 << b.number(2), sizes = first.upperBound
        var start = sizes + 3 * (parts - 1)
        guard start <= d.byteCount else { throw .short }
        l.parts = []
        for i in 0..<parts {
            let p = sizes + i * 3, left = d.byteCount - start
            let n = i == parts - 1 ? left : min(left, Int(d.load(fromByteOffset: p, as: UInt16.self, .littleEndian)) | Int(d.load(fromByteOffset: p + 2, as: UInt8.self)) << 16)
            l.parts.append(r.lowerBound + start..<r.lowerBound + start + n); start += n
        }
        let q = b.number(7), dy = b.maybe(4), d2 = b.maybe(4), a2 = b.maybe(4), dc = b.maybe(4), ac = b.maybe(4)
        for i in 0..<4 {
            let k = !l.hasSegments ? q : l.areAbsolute ? l.qualities[i] : l.qualities[i] + q
            func average(_ v: Int, _ most: Int = 127) -> Int32 { Int32(VP8Tables.averageSteps[min(max(v, 0), most)]) }
            func rest(_ v: Int) -> Int32 { Int32(VP8Tables.steps[min(max(v, 0), 127)]) }
            l.steps[i].small = SIMD2(average(k + dy), rest(k))
            l.steps[i].second = SIMD2(average(k + d2) * 2, max(8, rest(k + a2) * 155 / 100))
            l.steps[i].color = SIMD2(average(k + dc, 117), rest(k + ac))
        }
        // Which pictures become this one, or another one.
        var isGolden = true, isAlternate = true, goldenFrom = 0, alternateFrom = 0, isLast = true
        if !isKey {
            isGolden = b.next(128); isAlternate = b.next(128)
            if !isGolden { goldenFrom = b.number(2) }
            if !isAlternate { alternateFrom = b.number(2) }
            l.isTurned[2] = UInt8(b.bit(128)); l.isTurned[3] = UInt8(b.bit(128))
        }
        let before = l.odds, keeps = b.next(128)
        if !isKey { isLast = b.next(128) }
        for i in VP8Tables.tokens.indices where b.next(VP8Tables.changes[i]) { l.odds.numbers[i] = UInt8(b.number(8)) }
        l.canSkip = b.next(128)
        l.skipOdds = l.canSkip ? UInt8(b.number(8)) : 0
        if !isKey {
            l.movedOdds = UInt8(b.number(8)); l.lastOdds = UInt8(b.number(8)); l.goldenOdds = UInt8(b.number(8))
            if b.next(128) { for i in 0..<4 { l.odds.kinds[i] = UInt8(b.number(8)) } }
            if b.next(128) { for i in 0..<3 { l.odds.colors[i] = UInt8(b.number(8)) } }
            for i in 0..<38 where b.next(VP8Tables.motionChanges[i]) { let v = b.number(7); l.odds.motion[i] = UInt8(v > 0 ? v << 1 : 1) }
        }
        if b.isShort { throw .short }
        l.first = r.lowerBound + first.lowerBound..<r.lowerBound + first.upperBound; l.place = b.place

        count += 1
        let frame = Frame(layout!, number: count, order: Int(count)), isKept = isGolden || isAlternate || isLast
        jobs.append(VP8Job(look: l, data: data, frame: frame, isReference: isKept, others: isKey ? [] : others, map: l.hasSegments && !l.readsMap ? map : nil))
        if l.readsMap { map = frame }
        if isKey { others = [frame, frame, frame] } else {
            if alternateFrom > 0 { others[2] = others[alternateFrom == 1 ? 0 : 1] }
            if goldenFrom > 0 { others[1] = others[goldenFrom == 1 ? 0 : 2] }
            if isGolden { others[1] = frame }
            if isAlternate { others[2] = frame }
            if isLast { others[0] = frame }
        }
        look = l
        if !keeps { look.odds = before }
        if head >> 4 & 1 == 1 { show(frame, time) }
    }
}
