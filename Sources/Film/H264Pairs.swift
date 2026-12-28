// Film/H264Pairs.swift
// Pictures in which each pair of blocks above each other says whether these are its upper and lower half, or have every other line each. What
// is next to a block is then where its next pixels would be if it went on: in one block or two, at any height.

extension H264Blocks {
    /// A small block next to the one that is read: in which row of blocks, and which row of small ones in that.
    private struct Near { var at: Int, y: Int, small: Int }
    /// What is at a row of pixels of this block, or just above it, in the pair at the left, above, or at the right.
    private mutating func near(_ dx: Int, _ row: Int) -> Near? {
        var line = isCut ? 2 * row + y & 1 : (y & 1) * 16 + row, top = y & ~1
        if line < 0 { top -= 2; line += 32 } else if dx > 0 { return nil }
        guard 0..<wide ~= x + dx, top >= 0, parts[top * wide + x + dx] == partNumber else { return nil }
        let at = top * wide + x + dx, k = cuts[at] != 0 ? line & 1 : line >> 4, r = cuts[at] != 0 ? line >> 1 : line & 15
        return Near(at: at + k * wide, y: top + k, small: r >> 2)
    }
    // What only looks is mutating all the same: whatever isn't gets a copy of everything.

    /// The number of one of its small blocks, or of its quarters if there are two in a row.
    @inline(__always) private mutating func small(_ y: Int, _ x: Int, _ i: Int, _ j: Int, _ n: Int = 4) -> Int { (y &* n &+ j) &* wide &* n &+ x &* n &+ i }

    /// Says whether both blocks of the pair have every other line.
    private mutating func setCut(_ c: Bool) {
        isCut = c
        let top = (y & ~1) * wide + x
        cuts[top] = c ? 1 : 0; cuts[top + wide] = c ? 1 : 0
        source = c ? halfLayout : layout
        if c != isZigzagCut { setZigzag(c) }
    }
    /// The same as in the pair at the left, or in that above.
    private mutating func usualCut() -> Bool {
        let top = (y & ~1) * wide + x
        if x > 0, parts[top - 1] == partNumber { return cuts[top - 1] != 0 }
        return y > 1 && parts[top - 2 * wide] == partNumber && cuts[top - 2 * wide] != 0
    }
    private mutating func readCut() -> Bool {
        guard isArithmetic else { return bits.flag() }
        let top = (y & ~1) * wide + x
        return reader.bit(70 + (x > 0 && parts[top - 1] == partNumber && cuts[top - 1] != 0 ? 1 : 0) + (y > 1 && parts[top - 2 * wide] == partNumber && cuts[top - 2 * wide] != 0 ? 1 : 0)) == 1
    }

    /// Reads a block of a pair.
    mutating func readPaired() -> Bool {
        let isTop = y & 1 == 0, isWhole = part!.kind == .whole
        if isTop { setCut(usualCut()); isNextSkipped = nil }
        if isWhole { if isTop { setCut(readCut()) }; begin(); return block(part!) && (isArithmetic || !bits.isShort) }
        var isKnown = !isTop
        if isArithmetic {
            lookAround()
            var isSkipped = isNextSkipped ?? false
            if isTop || isNextSkipped == nil { isSkipped = self.isSkipped() }
            if isSkipped {
                if isTop {
                    // What the lower one has says how both are cut, unless it is skipped too.
                    parts[at] = partNumber; kinds[at] = .skipped
                    y += 1; at += wide
                    lookAround()
                    let isNext = self.isSkipped()
                    y -= 1; at -= wide
                    isNextSkipped = isNext
                    if !isNext { setCut(readCut()) }
                }
                begin(); skip(); lastChange = 0
                return true
            }
        } else {
            if skips < 0 { skips = bits.number(); if skips > wide * high || !bits.hasMore && skips == 0 { return false } }
            if skips > 0 {
                if isTop, skips == 1 { setCut(readCut()) }
                begin(); skip(); skips -= 1
                return true
            }
            skips = -1
            isKnown = !isTop
        }
        if !isKnown { setCut(readCut()) }
        begin()
        return block(part!) && (isArithmetic || !bits.isShort)
    }

    /// Finds the blocks around the next one, and where its pixels are.
    private mutating func lookAround() {
        own = y & 1; set = isCut ? 128 << own : 0
        let l = near(-1, 0), t = near(0, -1), c = near(-1, -1), r = near(1, -1), s = layout.stride, cs = layout.colorStride
        hasLeft = l != nil; hasTop = t != nil; hasCorner = c != nil; hasRight = r != nil
        leftAt = l?.at ?? 0; topAt = t?.at ?? 0; cornerAt = c?.at ?? 0; rightAt = r?.at ?? 0; cornerSmall = c?.small ?? 0
        if hasLeft { for i in 0..<4 { let n = near(-1, i * 4)!; leftRows[i] = n.y; leftSmall[i] = n.small } }
        line = isCut ? (y >> 1) * 16 : y * 16
        let high = 4 * down, first = isCut ? (y & ~1) * 16 + own : line, colorFirst = isCut ? (y & ~1) * high + own : y * high
        step = isCut ? 2 * s : s; colorStep = isCut ? 2 * cs : cs
        brightAt = layout.start + first * s + x * 16; colorAt = layout.colorStart + colorFirst * cs + x * 4 * across
    }
    mutating func beginPaired() {
        lookAround(); clear()
    }
    mutating func beginPairedCounts() {
        let above = topAt / wide
        for i in 0..<4 {
            count[cell(i, -1) & 63] = hasTop ? counts[small(above, x, i, 3)] : 64
            count[cell(-1, i) & 63] = hasLeft ? counts[small(leftRows[i], x - 1, 3, leftSmall[i])] : 64
        }
        for c in 0..<2 {
            for i in 0..<across { count[(64 + c * 64 + cell(i, -1)) & 255] = hasTop ? colorCounts[colorSmall(c, x, above, i, down - 1)] : 64 }
            for i in 0..<down {
                // Where there are as many rows as in brightness, they are next to the same ones.
                let k = i * 4 / down
                count[(64 + c * 64 + cell(-1, i)) & 255] = hasLeft ? colorCounts[colorSmall(c, x - 1, leftRows[k], across - 1, leftSmall[k] * down / 4)] : 64
            }
        }
    }
    mutating func beginPairedMotion() {
        let above = topAt / wide, count = isTwo ? 2 : 1, all = wide * high * 4
        /// Puts what a small block had into a cell. What had every other line went half as far, and counted halves.
        func take(_ l: Int, _ to: Int, _ n: Near?, _ x: Int, _ i: Int) {
            let c = (l * 64 + to) & 127
            guard let n else { places[c] = -2; v[c] = .zero; isFar[c] = 0; return }
            var p = motion.places[l * all + small(n.y, x, i >> 1, n.small >> 1, 2)], m = motion.vectors[l * all * 4 + small(n.y, x, i, n.small)]
            let isOther = cuts[n.at] != 0
            if isOther != isCut, p >= 0 { if isCut { p *= 2; m.y /= 2 } else { p >>= 1; m.y &*= 2 } }
            places[c] = p; v[c] = m
            isFar[c] = p > 0 && directs[n.at] >> UInt8(i >> 1 + n.small & 2) & 1 == 0 ? 1 : 0
        }
        func changed(_ n: Near, _ x: Int, _ i: Int) -> SIMD4<UInt8> {
            let c = changes[small(n.y, x, i, n.small)], isOther = cuts[n.at] != 0
            return isOther == isCut ? c : isCut ? c &>> SIMD4(0, 1, 0, 1) : c &<< SIMD4(0, 1, 0, 1)
        }
        let top = hasTop ? Near(at: topAt, y: above, small: 3) : nil
        for l in 0..<count {
            for i in 0..<16 { places[(l * 64 + cell(i & 3, i >> 2)) & 127] = -2 }
            for i in 0..<4 {
                let left = hasLeft ? Near(at: leftRows[i] * wide + x - 1, y: leftRows[i], small: leftSmall[i]) : nil
                take(l, cell(i, -1), top, x, i); take(l, cell(-1, i), left, x - 1, 3)
                // The corner of a piece further below isn't always next to what is at its left.
                if i > 0 { take(l, cell(6, i), near(-1, i * 4 - 1), x - 1, 3) }
            }
            take(l, cell(4, -1), hasRight ? Near(at: rightAt, y: rightAt / wide, small: 3) : nil, x + 1, 0)
            take(l, cell(-1, -1), hasCorner ? Near(at: cornerAt, y: cornerAt / wide, small: cornerSmall) : nil, x - 1, 3)
        }
        guard isArithmetic else { return }
        for i in 0..<4 {
            change[cell(i, -1) & 63] = top.map { changed($0, x, i) } ?? .zero
            change[cell(-1, i) & 63] = hasLeft ? changed(Near(at: leftRows[i] * wide + x - 1, y: leftRows[i], small: leftSmall[i]), x - 1, 3) : .zero
        }
    }
    mutating func beginPairedDirections(_ left: Bool, _ top: Bool) {
        let isAlone = look!.isIntraAlone
        for i in 0..<4 {
            direction[cell(i, -1) & 63] = !top ? -1 : kinds[topAt] == .small || kinds[topAt] == .middle ? directions[small(topAt / wide, x, i, 3)] : 2
            let k = hasLeft ? kinds[leftRows[i] * wide + x - 1] : .none, isThere = hasLeft && (k.isIntra || !isAlone)
            direction[cell(-1, i) & 63] = !isThere ? -1 : k == .small || k == .middle ? directions[small(leftRows[i], x - 1, 3, leftSmall[i])] : 2
        }
    }
    /// Which quarters at the left have numbers, as if they were of one block, and above them, whether its colours have.
    mutating func leftQuarters() -> Int {
        @inline(__always) func quarter(_ i: Int) -> Int { Int(quarters[leftRows[i] * wide + x - 1]) >> (1 + leftSmall[i] & 2) & 1 }
        return Int(quarters[leftAt]) & 0xF0 | quarter(0) << 1 | quarter(2) << 3
    }
    /// Whether pixels can be guessed from those at the left, for the upper and the lower half of the block.
    mutating func leftIsIntra() -> (Bool, Bool) {
        let top = (y & ~1) * wide + x - 1, a = kinds[top].isIntra, b = kinds[top + wide].isIntra
        if (cuts[top] != 0) == isCut { return (kinds[leftAt].isIntra, kinds[leftAt].isIntra) }
        return isCut ? (a, b) : (a && b, a && b)
    }

    // MARK: - Edges

    /// Smooths all edges of a row of pairs.
    /// - Parameter y: The first row of blocks.
    mutating func smooth(pairs y: Int) { for x in 0..<wide { for k in 0..<2 { smooth(paired: x, y + k) } } }

    private mutating func smooth(paired x: Int, _ y: Int) {
        let at = y * wide + x
        guard parts[at] >= 0 else { return }
        let how = smoothing[Int(parts[at])]
        if how.kind == 1 { return }
        let isCut = cuts[at] != 0, isLower = y & 1, top = y & ~1, isIntra = kinds[at].isIntra, n = numbered[at], shift = isCut ? 1 : 0, s = layout.stride, cs = layout.colorStride, high = 4 * self.down
        let p = layout.start + (isCut ? top * 16 + isLower : y * 16) * s + x * 16
        let colorLine = isCut ? top * high + isLower : y * high, c = layout.colorStart + colorLine * cs + x * 4 * self.across
        let step = s << shift, colorStep = cs << shift, jump = flags[at] & 8 != 0 ? 2 : 1
        let hasLeft = x > 0 && parts[at - 1] >= 0 && (how.kind != 2 || parts[at - 1] == parts[at]), isLikeLeft = hasLeft && cuts[at - 1] == cuts[at]
        let one = isIntra ? Edges() : different(x, y, hasLeft: isLikeLeft, hasTop: false, shift)
        /// One bit for each of four parts along an edge.
        @inline(__always) func down(_ m: UInt16, _ i: Int) -> Int { let v = Int(m >> UInt16(i)) & 0x1111; return (v | v >> 3 | v >> 6 | v >> 9) & 15 }
        @inline(__always) func across(_ m: UInt16, _ j: Int) -> Int { Int(m >> UInt16(4 * j)) & 15 }

        // At the left.
        if isLikeLeft {
            let isStrong = isIntra || kinds[at - 1].isIntra
            let two = down(n, 0) | down(numbered[at - 1], 3), other = down(one.left, 0)
            if isStrong || two | other != 0 { soften(p, step, c, colorStep, isDown: true, how, at, at - 1, two, other, isStrong) }
        } else if hasLeft {
            // One of both has every other line. Each block of the other kind is next to half of this one.
            for k in 0..<2 {
                let o = (top + k) * wide + x - 1, m = numbered[o]
                var two = 0
                for g in 0..<4 { if down(n, 0) >> (isCut ? 2 * k + g >> 1 : g) & 1 == 1 || down(m, 3) >> (isCut ? g : 2 * isLower + g >> 1) & 1 == 1 { two |= 1 << g } }
                soften(isCut ? p + 8 * k * step : p + k * s, isCut ? step : 2 * s, isCut ? c + high / 2 * k * colorStep : c + k * cs, isCut ? colorStep : 2 * cs, isDown: true, how, at, o, two, 15, isIntra || kinds[o].isIntra, isShort: true)
            }
        }
        for e in Swift.stride(from: jump, to: 4, by: jump) {
            let two = isIntra ? 0 : down(n, e) | down(n, e - 1), other = isIntra ? 0 : down(one.left, e)
            if isIntra || two | other != 0 { soften(p + 4 * e, step, e == 2 ? c + 4 : nil, colorStep, isDown: true, how, at, at, two, other, false) }
        }
        // Above.
        let above = isCut || isLower == 0 ? top - 2 : y - 1
        if above >= 0, parts[above * wide + x] >= 0, how.kind != 2 || parts[above * wide + x] == parts[at] {
            let isOtherCut = cuts[above * wide + x] != 0
            if !isCut, isOtherCut {
                // Every other line is smoothed with that half of the pair above.
                for k in 0..<2 {
                    let o = (above + k) * wide + x, isStrong = isIntra || kinds[o].isIntra
                    soften(p + k * s, 2 * s, c + k * cs, 2 * cs, isDown: false, how, at, o, isStrong ? 0 : across(n, 0) | across(numbered[o], 3), isStrong ? 0 : 15, false)
                }
            } else {
                let o = (isCut ? isOtherCut ? above + isLower : above + 1 : isLower == 0 ? above + 1 : above) * wide + x, isEither = isIntra || kinds[o].isIntra
                let two = isEither ? 0 : across(n, 0) | across(numbered[o], 3), other = isEither ? 0 : isCut != isOtherCut ? 15 : apart(x, y, o / wide, shift)
                if isEither || two | other != 0 { soften(p, step, c, colorStep, isDown: false, how, at, o, two, other, isEither && !isCut) }
            }
        }
        // Colours always have the smaller blocks, so where they have as many rows as pixels, there are edges that brightness doesn't have.
        let isTall = self.down == 4 && !isAlike
        for e in Swift.stride(from: isTall ? 1 : jump, to: 4, by: isTall ? 1 : jump) {
            let two = isIntra ? 0 : across(n, e) | across(n, e - 1), other = isIntra ? 0 : across(one.top, e), color = isTall ? e : e == 2 ? 1 : nil
            if isIntra || two | other != 0 { soften(e % jump == 0 ? p + 4 * e * step : nil, step, color.map { c + 4 * $0 * colorStep }, colorStep, isDown: false, how, at, at, two, other, false) }
        }
    }
    /// Which small blocks at the upper edge come from another picture than those above, or from farther away.
    private mutating func apart(_ x: Int, _ y: Int, _ above: Int, _ shift: Int) -> Int {
        var m = 0
        for i in 0..<4 { if isApart(small(y, x, i >> 1, 0, 2), small(above, x, i >> 1, 1, 2), small(y, x, i, 0), small(above, x, i, 3), shift) { m |= 1 << i } }
        return m
    }
    /// Smooths one edge in brightness, and in colours if they have it.
    /// - Parameters:
    ///   - at: The block whose edge it is, and then the one at the other side.
    ///   - isShort: Whether it is half as long.
    private mutating func soften(_ p: Int?, _ step: Int, _ c: Int?, _ colorStep: Int, isDown: Bool, _ how: (kind: Int, alpha: Int, beta: Int, colors: SIMD2<Int>), _ at: Int, _ other: Int, _ two: Int, _ one: Int, _ isStrong: Bool, isShort: Bool = false) {
        let a = Int(scales[at]), m = Mark(near: Int(scales[other]), two: two, one: one, isStrong: isStrong), n = isShort ? 8 : 16
        if let p {
            for k in 0..<(isAlike ? 3 : 1) { let e = edge(k, a, m, how, n / 4); if e.isOn { N.smooth(&planes[k], p, step, isDown: isDown, e, false, n, bits(k)) } }
        }
        guard let c, hasColor, !isAlike else { return }
        let count = isDown ? n * down / 4 : 8
        for k in 1..<3 { let g = edge(k, a, m, how, count / 4); if g.isOn { N.smooth(&planes[k], c, colorStep, isDown: isDown, g, true, count, bits(1)) } }
    }
}
