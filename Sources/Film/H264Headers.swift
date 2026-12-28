// Film/H264Headers.swift
// What a film, its pictures and their parts say about themselves.

import MediaBits

/// What all of a film has in common.
struct H264Film: Equatable {
    var profile = 0, number = 0, colorKind = 1, frameBits = 4, orderKind = 0, orderBits = 4
    var isOrderPlain = false, plainOffset = 0, lowerOffset = 0, offsets: [Int] = []
    var references = 0, canSkip = false, wide = 0, high = 0, isDirectCoarse = false
    /// How many bits numbers have, for brightness and for colours, and whether blocks can keep all of what they were.
    var bits = SIMD2(8, 8), canBeExact = false
    /// Whether pictures can have been taken as two halves, each with every other line, and whether each pair of blocks can say which it is.
    var isMixed = false, isAdaptive = false
    /// How many pixels at the edges aren't to be seen.
    var crop = (left: 0, right: 0, top: 0, bottom: 0)
    /// How many pictures can come later than those that are shown after them.
    var delay: Int?
    var colors = PictureColors()
    /// What each frequency is multiplied with, in 6 lists of 16 and 6 of 64.
    var matrices: H264Matrices?
    var layout: PictureLayout { PictureLayout(width: wide * 16, height: high * 16, fewer: fewer) }
    /// That of every other line.
    var halfLayout: PictureLayout { PictureLayout(width: wide * 16, height: high * 8, fewer: fewer) }
    /// 1 where there are half as many colours as pixels. Films without any are taken as if they had as few as others.
    var fewer: SIMD2<Int> { SIMD2(colorKind == 3 ? 0 : 1, colorKind > 1 ? 0 : 1) }
    /// The same for a half that is made on its own.
    var half: H264Film { var f = self; f.high /= 2; return f }
    static func == (a: Self, b: Self) -> Bool { a.wide == b.wide && a.high == b.high && a.isMixed == b.isMixed && a.isAdaptive == b.isAdaptive && a.references == b.references && a.crop == b.crop && a.colorKind == b.colorKind && a.bits == b.bits && a.canBeExact == b.canBeExact }

    init(_ d: [UInt8]) throws(MediaError) {
        var b = FilmBits(d)
        profile = b.take(8)
        let limits = b.take(8), level = b.take(8)
        number = b.number()
        if [100, 110, 122, 244, 44, 83, 86, 118, 128].contains(profile) {
            colorKind = b.number()
            guard colorKind < 4 else { throw .damaged }
            // Colours can also be three pictures of their own. Only films that test decoders are like that, and hardly any decoder can read them.
            if colorKind == 3, b.flag() { throw .unsupported }
            bits = SIMD2(b.number() + 8, b.number() + 8); canBeExact = b.flag()
            guard bits.x < 15, bits.y < 15 else { throw .damaged }
            if b.flag() { matrices = H264Matrices(&b, colorKind == 3 ? 12 : 8, nil) }
        }
        frameBits = b.number() + 4; orderKind = b.number()
        if orderKind == 0 { orderBits = b.number() + 4 } else if orderKind == 1 {
            isOrderPlain = b.flag(); plainOffset = b.signedNumber(); lowerOffset = b.signedNumber()
            let n = b.number()
            guard n < 256 else { throw .damaged }
            for _ in 0..<n { offsets.append(b.signedNumber()) }
        }
        references = b.number(); canSkip = b.flag(); wide = b.number() + 1; high = b.number() + 1
        isMixed = !b.flag()
        if isMixed { high *= 2; isAdaptive = b.flag() }
        isDirectCoarse = b.flag()
        if b.flag() { let x = colorKind == 1 || colorKind == 2 ? 2 : 1, y = (colorKind == 1 ? 2 : 1) * (isMixed ? 2 : 1); crop = (b.number() * x, b.number() * x, b.number() * y, b.number() * y) }
        guard !b.isShort, frameBits < 17, orderBits < 17, orderKind < 3, references < 17, 1...1024 ~= wide, 1...1024 ~= high, crop.left + crop.right < wide * 16, crop.top + crop.bottom < high * 16, isDirectCoarse || !isMixed else { throw .damaged }
        if b.flag() { readUse(&b) }
        if delay == nil {
            // Films that must not wait say so with their profile. Otherwise as many as there is room for.
            if [44, 86, 100, 110, 122, 244].contains(profile), limits & 16 != 0 { delay = 0 }
            else {
                let room = [9: 396, 10: 396, 11: limits & 16 != 0 ? 396 : 900, 12: 2376, 13: 2376, 20: 2376, 21: 4752, 22: 8100, 30: 8100, 31: 18000, 32: 20480, 40: 32768, 41: 32768, 42: 34816, 50: 110400, 51: 184320, 52: 184320][level] ?? 696320
                delay = min(room / (wide * high), 16)
            }
        }
    }
    private mutating func readUse(_ b: inout FilmBits) {
        if b.flag(), b.take(8) == 255 { b.skip(32) }
        if b.flag() { b.skip(1) }
        if b.flag() {
            b.skip(3); colors.isFull = b.flag()
            if b.flag() { colors.primaries = b.take(8); colors.transfer = b.take(8); colors.matrix = b.take(8) }
        }
        if b.flag() { _ = b.number(); _ = b.number() }
        if b.flag() { b.skip(65) }
        var hasBuffer = false
        for _ in 0..<2 where b.flag() {
            hasBuffer = true
            let n = b.number()
            b.skip(8)
            for _ in 0..<min(n + 1, 32) { _ = b.number(); _ = b.number(); b.skip(1) }
            b.skip(20)
        }
        if hasBuffer { b.skip(1) }
        b.skip(1)
        if b.flag() { b.skip(1); for _ in 0..<4 { _ = b.number() }; delay = b.number(); if b.isShort || delay! > 16 { delay = nil } }
    }
}

struct H264Matrices: Equatable {
    /// Those of 4 by 4 are for blocks that are made from what is around them, in brightness and both colours, and then for others. Those of 8 by 8
    /// change between both kinds.
    var four: [[UInt8]] = [], eight: [[UInt8]] = []

    /// The same for blocks that have every other line.
    static let cut4: [UInt8] = [0, 4, 1, 8, 12, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15]
    static let cut8: [UInt8] = [
        0, 8, 16, 1, 9, 24, 32, 17, 2, 25, 40, 48, 56, 33, 10, 3, 18, 41, 49, 57, 26, 11, 4, 19, 34, 42, 50, 58, 27, 12, 5, 20,
        35, 43, 51, 59, 28, 13, 6, 21, 36, 44, 52, 60, 29, 14, 22, 37, 45, 53, 61, 30, 7, 15, 38, 46, 54, 62, 23, 31, 39, 47, 55, 63
    ]
    static let zigzag4: [UInt8] = [0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15]
    static let zigzag8: [UInt8] = {
        var all: [UInt8] = []
        for s in 0..<15 { for k in 0...s { let x = s & 1 == 0 ? k : s - k, y = s - x; if x < 8, y < 8 { all.append(UInt8(y * 8 + x)) } } }
        return all
    }()
    static let usual4: [[UInt8]] = (0..<2).map { Array(H264Tables.matrix4[$0 * 16..<$0 * 16 + 16]) }
    static let usual8: [[UInt8]] = (0..<2).map { Array(H264Tables.matrix8[$0 * 64..<$0 * 64 + 64]) }
    static let flat = H264Matrices()

    init() { four = [[UInt8]](repeating: [UInt8](repeating: 16, count: 16), count: 6); eight = [[UInt8]](repeating: [UInt8](repeating: 16, count: 64), count: 6) }
    /// - Parameter film: Those that parts of a film use if they have none.
    init(_ b: inout FilmBits, _ count: Int, _ film: H264Matrices?) {
        func list(_ n: Int, _ usual: [UInt8], _ before: [UInt8]) -> [UInt8] {
            if !b.flag() { return before }
            let zigzag = n == 16 ? Self.zigzag4 : Self.zigzag8
            var all = [UInt8](repeating: 0, count: n), last = 8, next = 8
            for i in 0..<n {
                if next != 0 { next = (last + b.signedNumber()) & 255; if i == 0, next == 0 { return usual } }
                last = next == 0 ? last : next
                all[Int(zigzag[i])] = UInt8(last)
            }
            return all
        }
        for i in 0..<6 { four.append(list(16, Self.usual4[i / 3], i % 3 == 0 ? film?.four[i] ?? Self.usual4[i / 3] : four[i - 1])) }
        for i in 0..<6 {
            let before = i < 2 || i >= count - 6 ? film?.eight[i] ?? Self.usual8[i & 1] : eight[i - 2]
            eight.append(i < count - 6 ? list(64, Self.usual8[i & 1], before) : before)
        }
    }
}

/// What some pictures have in common.
struct H264Look {
    var number = 0, film = 0, isArithmetic = false, hasLowerOrder = false, counts = SIMD2(1, 1), isWeighted = false, bothWeighted = 0
    var scale = 26, colorOffsets = SIMD2(0, 0), hasSmoothing = false, isMisread = false, isIntraAlone = false, canRepeat = false, hasEights = false
    var matrices: H264Matrices?

    init(_ d: [UInt8], _ films: [H264Film?]) throws(MediaError) {
        var b = FilmBits(d)
        number = b.number(); film = b.number()
        isArithmetic = b.flag(); hasLowerOrder = b.flag()
        // Parts that aren't in order were for phones that lost a lot, and nobody else has them.
        guard b.number() == 0 else { throw .unsupported }
        counts = SIMD2(b.number() + 1, b.number() + 1); isWeighted = b.flag(); bothWeighted = b.take(2)
        scale = 26 + b.signedNumber(); _ = b.signedNumber()
        colorOffsets = SIMD2(repeating: b.signedNumber())
        hasSmoothing = b.flag(); isIntraAlone = b.flag(); canRepeat = b.flag()
        guard !b.isShort, 0..<256 ~= number, 0..<32 ~= film else { throw .damaged }
        matrices = films[film]?.matrices
        if b.hasMore {
            hasEights = b.flag()
            if b.flag() { matrices = H264Matrices(&b, hasEights ? films[film]?.colorKind == 3 ? 12 : 8 : 6, matrices) }
            colorOffsets[1] = b.signedNumber()
        }
    }
}

enum PartKind: Int { case one, two, whole }

/// How a prediction is made lighter or darker.
struct Weight: Equatable { var factor: Int32 = 1, offset: Int32 = 0 }
/// For one picture of a list: brightness and both colours.
struct Weights {
    var all = InlineArray<3, Weight>(repeating: Weight())
    /// Whether nothing changes.
    @inline(__always) func isPlain(_ c: Int, _ shift: Int) -> Bool { all[c].offset == 0 && all[c].factor == 1 << Int32(truncatingIfNeeded: shift) }
}

/// What a part of a picture says before its blocks.
struct H264Part {
    var first = 0, kind = PartKind.whole, look = 0, frameNumber = 0, isKey = false, keyNumber = 0, isReference = false
    /// Whether it is of one half of a picture only, and whether that is the one that begins with the second line.
    var isHalf = false, isLower = false
    var orderLow = 0, orderDelta = SIMD2(0, 0), repeated = 0
    var isDirectSpatial = false, counts = SIMD2(0, 0)
    /// How the lists of pictures are changed: what kind of change, and by how much.
    var changes: [[(kind: Int, value: Int)]] = [[], []]
    var brightShift = 0, colorShift = 0, weights: [[Weights]] = [[], []]
    /// What happens with pictures that others were made from.
    var isLongKey = false, dropsKept = false, marks: [(kind: Int, a: Int, b: Int)] = []
    var start = 0, scale = 0, smoothing = 0, alpha = 0, beta = 0

    init(_ b: inout FilmBits, _ head: Int, _ films: [H264Film?], _ looks: [H264Look?]) throws(MediaError) {
        isKey = head & 31 == 5; isReference = head & 0x60 != 0
        first = b.number()
        switch b.number() % 5 { case 0: kind = .one; case 1: kind = .two; case 2: kind = .whole; default: throw .unsupported }
        look = b.number()
        guard look < 256, let l = looks[look], let f = films[l.film] else { throw .damaged }
        frameNumber = b.take(f.frameBits)
        if f.isMixed { isHalf = b.flag(); if isHalf { isLower = b.flag() } }
        if isKey { keyNumber = b.number() }
        if f.orderKind == 0 { orderLow = b.take(f.orderBits); if l.hasLowerOrder, !isHalf { orderDelta[0] = b.signedNumber() } }
        if f.orderKind == 1, !f.isOrderPlain { orderDelta[0] = b.signedNumber(); if l.hasLowerOrder, !isHalf { orderDelta[1] = b.signedNumber() } }
        if l.canRepeat { repeated = b.number() }
        if kind == .two { isDirectSpatial = b.flag() }
        if kind != .whole {
            counts = l.counts
            if b.flag() { counts[0] = b.number() + 1; if kind == .two { counts[1] = b.number() + 1 } }
            if kind == .one { counts[1] = 0 }
            guard counts[0] <= 32, counts[1] <= 32 else { throw .damaged }
            for i in 0..<(kind == .two ? 2 : 1) where b.flag() {
                while true { let k = b.number(); if k > 2 || b.isShort { break }; changes[i].append((k, b.number())) }
            }
            if l.isWeighted && kind == .one || l.bothWeighted == 1 && kind == .two {
                brightShift = b.number(); if f.colorKind > 0 { colorShift = b.number() }
                guard brightShift < 8, colorShift < 8 else { throw .damaged }
                for i in 0..<(kind == .two ? 2 : 1) {
                    for _ in 0..<counts[i] {
                        var w = Weights()
                        w.all[0].factor = 1 << Int32(brightShift); w.all[1].factor = 1 << Int32(colorShift); w.all[2].factor = w.all[1].factor
                        if b.flag() { w.all[0] = Weight(factor: Int32(b.signedNumber()), offset: Int32(b.signedNumber())) }
                        if f.colorKind > 0, b.flag() { for c in 1..<3 { w.all[c] = Weight(factor: Int32(b.signedNumber()), offset: Int32(b.signedNumber())) } }
                        weights[i].append(w)
                    }
                }
            }
        }
        if isReference {
            if isKey { dropsKept = b.flag(); isLongKey = b.flag() } else if b.flag() {
                while true {
                    let k = b.number()
                    if k == 0 || k > 6 || b.isShort { break }
                    marks.append((k, k != 5 ? b.number() : 0, k == 3 ? b.number() : 0))
                }
            }
        }
        if l.isArithmetic, kind != .whole { start = b.number() + 1 }
        scale = l.scale + b.signedNumber()
        if l.hasSmoothing { smoothing = b.number(); if smoothing != 1 { alpha = b.signedNumber() * 2; beta = b.signedNumber() * 2 } }
        guard !b.isShort, -6 * (f.bits.x - 8)..<52 ~= scale, start < 4, smoothing < 3, abs(alpha) < 13, abs(beta) < 13 else { throw .damaged }
    }
}
