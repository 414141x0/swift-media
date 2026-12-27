// Film/H264Halves.swift
// Pictures of two halves, each with every other line: how halves are taken out of a picture and put together, and how the motion of one is
// seen by another kind.

extension PictureLayout {
    /// A band of a half, for which `self` is the layout, of the whole picture `p`, whose rows have what is around them already.
    /// - Parameters:
    ///   - which: 0 for the half with the first line, 1 for that with the second.
    ///   - from: How many rows are around the picture above it.
    fileprivate func add(half k: Int, _ which: Int, of p: borrowing [UInt8], isColor: Bool, to out: inout [UInt8]) {
        let half = isColor ? 1 : 0, s = stride >> half, r = room >> half, h = (height + half) >> half
        for y in rows(k, half) { let at = (r + 2 * min(max(y, 0), h - 1) + which) * s; out += p[at..<at + s] }
    }
    /// A band of the whole picture, for which `self` is the layout, of its two halves.
    fileprivate func add(_ k: Int, of halves: [Frame], _ plane: Int, to out: inout [UInt8]) {
        let half = plane > 0 ? 1 : 0, s = stride >> half, b = border >> half, h = (height + half) >> half
        for y in rows(k, half) { let v = min(max(y, 0), h - 1), (band, at) = halves[v & 1].row(plane, v >> 1); out += band.bytes[at - b..<at - b + s] }
    }
    /// The rows of a band, with those around it.
    private func rows(_ k: Int, _ half: Int) -> Range<Int> {
        (k * high) >> half - room >> half..<(k == count - 1 ? (height + half) >> half + room >> half : ((k + 1) * high) >> half)
    }
}

extension Frame {
    /// Makes those bands for which there is enough of both halves.
    func weave() {
        let done = min(halves[0].count, halves[1].count), rows = done == halves[0].layout.count ? layout.height : 2 * done * layout.high
        while count < layout.count, min((count + 1) * layout.high, layout.height) <= rows {
            var all: [UInt8] = []
            all.reserveCapacity(layout.size(count))
            for plane in 0..<3 { layout.add(count, of: halves, plane, to: &all) }
            add(Band(bytes: all))
        }
    }
}

extension H264Blocks {
    /// Gives away the bands of both halves of a picture that was made as a whole.
    /// - Parameter rows: How many rows of it are there.
    mutating func showHalves(_ f: Frame, _ rows: Int) {
        let l = halfLayout
        while halvesOut < l.count, 2 * min((halvesOut + 1) * l.high, l.height) <= rows {
            for h in 0..<2 {
                var all: [UInt8] = []
                all.reserveCapacity(l.size(halvesOut))
                l.add(half: halvesOut, h, of: planes.y, isColor: false, to: &all)
                l.add(half: halvesOut, h, of: planes.u, isColor: true, to: &all); l.add(half: halvesOut, h, of: planes.v, isColor: true, to: &all)
                f.halves[h].add(Band(bytes: all))
            }
            halvesOut += 1
        }
    }

    /// Where the motion of the same place is in another picture.
    struct SameMotion {
        /// The picture that has it, the row of blocks for the upper and the lower half of a block, and which row of small blocks in those.
        var frame: Frame, rows: SIMD2<Int>, small: SIMD2<Int>
        /// 1 if a half had it and it is for a whole picture, -1 if it is the other way round.
        var grows = 0
        /// The motion as this kind of picture sees it, and the picture or half that it came from.
        @inline(__always) func seen(_ m: SIMD2<Int16>, _ picture: Int32, _ own: Int) -> (SIMD2<Int16>, Int32) {
            switch grows {
            case 1: (SIMD2(m.x, m.y &* 2), picture | 3)
            case -1: (SIMD2(m.x, m.y / 2), picture & ~3 | Int32(own + 1))
            default: (m, picture)
            }
        }
    }
    /// The same for films that can have halves.
    mutating func sameMotion(_ other: Reference) -> SameMotion {
        let straight = SIMD2(0, 3), wholeSmall = SIMD2(0, 2), halfSmall = SIMD2(2 * (y & 1), 2 * (y & 1) + 1)
        if half != nil {
            if other.frame.isHalf { return SameMotion(frame: other.frame, rows: SIMD2(y, y), small: straight) }
            let w = other.whole!, r = 2 * y
            if isCutThere(w, r) { return SameMotion(frame: w, rows: SIMD2(repeating: r + own), small: straight) }
            return SameMotion(frame: w, rows: SIMD2(r, r + 1), small: wholeSmall, grows: -1)
        }
        let w = isCut ? other.whole! : other.frame
        if w.isHalf {
            if isCut { return SameMotion(frame: w.halves[own], rows: SIMD2(repeating: y / 2), small: straight) }
            return SameMotion(frame: w.halves[nearer(w)], rows: SIMD2(repeating: y / 2), small: halfSmall, grows: 1)
        }
        if !isPaired || isCutThere(w, y) == isCut { return SameMotion(frame: w, rows: SIMD2(y, y), small: straight) }
        if isCut { return SameMotion(frame: w, rows: SIMD2(y & ~1, y | 1), small: wholeSmall, grows: -1) }
        return SameMotion(frame: w, rows: SIMD2(repeating: y & ~1 + nearer(w)), small: halfSmall, grows: 1)
    }
    /// Gets the motion of a band of another picture, which most often is the one that is there already.
    @inline(__always) mutating func see(_ f: Frame, _ k: Int) {
        if motionOf != SIMD2(f.number, Int32(truncatingIfNeeded: k)) { motionThere = f.band(k).motion; motionOf = SIMD2(f.number, Int32(truncatingIfNeeded: k)) }
    }
    /// Which half of another picture is shown nearer to this one.
    private mutating func nearer(_ f: Frame) -> Int { abs(f.halves[0].order - orders[0]) < abs(f.halves[1].order - orders[0]) ? 0 : 1 }
    /// Whether the block at the same place of another picture has every other line.
    private mutating func isCutThere(_ f: Frame, _ row: Int) -> Bool {
        let k = f.layout.band(row * 16)
        see(f, k)
        return !motionThere.cuts.isEmpty && motionThere.cuts[(row - k * layout.high / 16) * wide + x] != 0
    }
}
