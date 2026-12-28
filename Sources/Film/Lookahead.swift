// Film/Lookahead.swift
// Looks at pictures of half the size before they are written, to find out which of them are best made from which others.

import MediaBits
import SIMDKit
import _Concurrency

/// A picture of half the size, in blocks of 16 by 16 pixels, each of which is four blocks of a film.
struct SmallPicture: Sendable {
    typealias B = Blocks.B
    typealias V = SIMD2<Int16>
    let wide: Int, high: Int
    private let pixels: [UInt8], stride: Int
    /// How much each block takes if it is guessed from around it.
    let alone: [Int32]

    init(_ p: borrowing FilmNumbers, width: Int, height: Int) {
        let from = (width + 15) & ~15, w = from / 2, h = (height + 15) / 16 * 8
        wide = (w + 15) / 16; high = (h + 15) / 16; stride = wide * 16 + 16
        // One row and column more at each side, where the nearest pixels go on.
        var d = [UInt8](repeating: 0, count: stride * (high * 16 + 2))
        do {
            let s = p.y.span.bytes
            var m = d.mutableSpan, o = m.mutableBytes
            for y in 0..<high * 16 {
                let r = min(y, h - 1) * 2 * from, to = (y + 1) * stride + 1
                for x in Swift.stride(from: 0, to: wide * 16, by: 8) {
                    let k = r + min(x, w - 8) * 2, a = Blocks.load(s, k), b = Blocks.load(s, k + from)
                    var v = SIMD8<UInt8>(truncatingIfNeeded: (SIMD8<UInt16>(truncatingIfNeeded: a.evenHalf) &+ SIMD8<UInt16>(truncatingIfNeeded: a.oddHalf) &+ SIMD8<UInt16>(truncatingIfNeeded: b.evenHalf) &+ SIMD8<UInt16>(truncatingIfNeeded: b.oddHalf) &+ SIMD8<UInt16>(repeating: 2)) &>> 2)
                    if x >= w { v = SIMD8(repeating: v[7]) }
                    o.storeBytes(of: v, toByteOffset: to + x, as: SIMD8<UInt8>.self)
                }
            }
            for y in 1...high * 16 { m[y * stride] = m[y * stride + 1]; m[y * stride + wide * 16 + 1] = m[y * stride + wide * 16] }
            for x in 0..<stride { m[x] = m[stride + x]; m[(high * 16 + 1) * stride + x] = m[high * 16 * stride + x] }
        }
        pixels = d
        let row = stride, wide = wide
        var all = [Int32](repeating: 0, count: wide * high)
        let mask = B(repeating: 255), s = d.span.bytes
        for i in all.indices {
            let at = row + 1 + (i / wide * row + i % wide) * 16
            var target = Rows(repeating: .zero), guess = Rows(repeating: .zero), cost = 0
            for r in 0..<16 { target[r] = Blocks.load(s, at + r * row) }
            for half in 0..<2 {
                let a = at + half * 8 * row, above = Blocks.load(s, a - row)
                @inline(__always) func left(_ r: Int, _ x: Int) -> SIMD8<UInt8> { SIMD8(repeating: d[a + r * row + x - 1]) }
                var part = Rows(repeating: .zero), l = SIMD2(0, 0)
                for r in 0..<8 { part[r] = target[half * 8 + r]; guess[r] = above; l[0] += Int(d[a + r * row - 1]); l[1] += Int(d[a + r * row + 7]) }
                // The nearest of three guesses is taken.
                var best = guess, least = Self.difference(guess, part, 8)
                for r in 0..<8 { guess[r] = B(lowHalf: left(r, 0), highHalf: left(r, 8)) }
                let across = Self.difference(guess, part, 8)
                if across < least { least = across; best = guess }
                let mean = B(lowHalf: SIMD8(repeating: UInt8((l[0] + Int(SIMD8<UInt16>(truncatingIfNeeded: above.lowHalf).wrappedSum()) + 8) >> 4)), highHalf: SIMD8(repeating: UInt8((l[1] + Int(SIMD8<UInt16>(truncatingIfNeeded: above.highHalf).wrappedSum()) + 8) >> 4)))
                for r in 0..<8 { guess[r] = mean }
                if Self.difference(guess, part, 8) < least { best = guess }
                cost += Blocks.effort(best, part, 8, mask)
            }
            all[i] = Int32(cost)
        }
        alone = all
    }

    /// How different the first rows of pixels are.
    @inline(__always) private static func difference(_ a: borrowing Rows, _ b: borrowing Rows, _ n: Int) -> Int {
        let one = B(repeating: 1)
        var s = SIMD4<UInt32>.zero
        for r in 0..<n { s = s.adding(products: a[r & 15].distance(to: b[r & 15]), one) }
        return Int(s.wrappedSum())
    }
    /// How the blocks of a picture have moved since another one, in pixels of the whole picture, and what they take then.
    struct Moved: Sendable { var vectors: [V], costs: [Int32] }

    /// Finds the blocks of this picture in another one.
    /// - Parameter hints: Where they could be, if anything is known.
    func moved(from o: SmallPicture, _ hints: [V]) -> Moved {
        var m = Moved(vectors: [V](repeating: .zero, count: alone.count), costs: alone)
        let d = pixels.span.bytes, e = o.pixels.span.bytes, one = B(repeating: 1), mask = B(repeating: 255), s = stride
        for i in alone.indices {
            let x = i % wide * 16, y = i / wide * 16, at = s + 1 + y * s + x, low = V(Int16(-x), Int16(-y)), high = V(Int16(wide * 16 - 16 - x), Int16(high * 16 - 16 - y))
            var target = Rows(repeating: .zero), guess = Rows(repeating: .zero), best = V.zero, cost = Int.max
            for r in 0..<16 { target[r] = Blocks.load(d, at + r * s) }
            @inline(__always) func attempt(_ v: V) {
                let v = v.clamped(lowerBound: low, upperBound: high), a = at &+ Int(v.y) &* s &+ Int(v.x)
                var t = SIMD4<UInt32>.zero
                for r in 0..<16 { t = t.adding(products: Blocks.load(e, a &+ r &* s).distance(to: target[r]), one) }
                let c = Int(t.wrappedSum()) &+ (v == .zero ? 0 : 16)
                if c < cost { cost = c; best = v }
            }
            attempt(.zero); if !hints.isEmpty { attempt(hints[i] &>> 1) }
            if x > 0 { attempt(m.vectors[i - 1] &>> 1) }
            if y > 0 { attempt(m.vectors[i - wide] &>> 1); if x + 16 < wide * 16 { attempt(m.vectors[i - wide + 1] &>> 1) } }
            // What is as good as this can't become much better.
            for _ in 0..<(cost < 200 ? 0 : 12) {
                let from = best
                attempt(from &+ V(-2, 0)); attempt(from &+ V(2, 0)); attempt(from &+ V(-1, -2)); attempt(from &+ V(1, -2)); attempt(from &+ V(-1, 2)); attempt(from &+ V(1, 2))
                if best == from { break }
            }
            if cost >= 200 { let from = best; attempt(from &+ V(-1, 0)); attempt(from &+ V(1, 0)); attempt(from &+ V(0, -1)); attempt(from &+ V(0, 1)) }
            // The same between pixels.
            let whole = best, a = at &+ Int(whole.y) &* s &+ Int(whole.x)
            best = whole &<< 1; cost = .max
            @inline(__always) func attemptBetween(_ v: V) {
                let b = a &+ Int(v.y) &* s &+ Int(v.x)
                var other = Rows(repeating: .zero)
                for r in 0..<16 { other[r] = Blocks.load(e, a &+ r &* s).mean(with: Blocks.load(e, b &+ r &* s)) }
                let c = Self.difference(other, target, 16)
                if c < cost { cost = c; best = whole &<< 1 &+ v; guess = other }
            }
            attemptBetween(.zero)
            if cost >= 200 { attemptBetween(V(-1, 0)); attemptBetween(V(1, 0)); attemptBetween(V(0, -1)); attemptBetween(V(0, 1)) }
            m.vectors[i] = best; m.costs[i] = Int32(Blocks.effort(guess, target, 16, mask))
        }
        return m
    }
    /// What is left of a picture that has moved like this, if less than `still` in a block isn't written.
    func left(_ m: Moved?, _ still: Int) -> Int { (m?.costs ?? alone).indices.reduce(0) { $0 + max(Int(min(m?.costs[$1] ?? .max, alone[$1])) - still, 0) } }
    /// What this picture takes between two others, if how it has moved since both is known.
    func between(_ a: SmallPicture, _ v: Moved, _ b: SmallPicture, _ w: Moved, _ still: Int) -> Int {
        let d = pixels.span.bytes, e = a.pixels.span.bytes, f = b.pixels.span.bytes, mask = B(repeating: 255), s = stride
        var sum = 0
        for i in alone.indices {
            let at = s + 1 + (i / wide * s + i % wide) * 16, m = v.vectors[i], n = w.vectors[i]
            var target = Rows(repeating: .zero), guess = Rows(repeating: .zero)
            let p = at + Int(m.y >> 1) * s + Int(m.x >> 1), p2 = p + Int(m.y & 1) * s + Int(m.x & 1), q = at + Int(n.y >> 1) * s + Int(n.x >> 1), q2 = q + Int(n.y & 1) * s + Int(n.x & 1)
            for r in 0..<16 {
                let k = r &* s
                target[r] = Blocks.load(d, at &+ k)
                guess[r] = Blocks.load(e, p &+ k).mean(with: Blocks.load(e, p2 &+ k)).mean(with: Blocks.load(f, q &+ k).mean(with: Blocks.load(f, q2 &+ k)))
            }
            sum += max(min(Blocks.effort(guess, target, 16, mask), Int(min(v.costs[i], w.costs[i], alone[i]))) - still, 0)
        }
        return sum
    }
}

/// The pictures that come next, and how they belong together.
struct Lookahead {
    typealias V = SIMD2<Int16>
    typealias Moved = SmallPicture.Moved
    struct One: Sendable {
        let numbers: FilmNumbers, small: SmallPicture
        /// How it has moved since the one before.
        var step: Moved?
    }
    /// How many pictures at most belong together.
    static let most = 8

    /// Those that are there, after the last one that is planned.
    private(set) var all: [One] = []
    private var last: SmallPicture?
    private(set) var latest: SmallPicture?
    /// How they have moved since others, by the places of both, where -1 is the last one that is planned.
    private var known: [SIMD2<Int>: Moved] = [:]
    let workers: Int

    init(workers: Int) { self.workers = max(workers, 1) }

    /// Takes the next pictures.
    mutating func add(_ p: [One]) { all += p; latest = p.last?.small ?? latest }
    /// Looks at pictures that follow each other, the first of them after another one.
    static func look(at p: [FilmPicture], after latest: SmallPicture?, workers: Int) async -> [One] {
        var new = await each(p.count, workers) { i in let n = FilmNumbers(p[i]); return One(numbers: n, small: SmallPicture(n, width: p[i].width, height: p[i].height)) }
        let these = new, steps = await each(p.count, workers) { i in (i == 0 ? latest : these[i - 1].small).map { these[i].small.moved(from: $0, []) } }
        for i in new.indices { new[i].step = steps[i] }
        return new
    }
    /// How a picture has moved since another one, if that was looked at.
    func moved(_ i: Int, since j: Int) -> [V] { known[SIMD2(i, j)]?.vectors ?? (i == j + 1 ? all[i].step?.vectors : nil) ?? [] }

    /// What isn't written of a small block, as it would hardly be seen.
    private static func still(_ scale: Double) -> Int { Int(100 * Maths.exp2(scale / 6 - 2)) }
    /// Whether it helps little to know the picture before.
    private func isCut(_ o: One, _ scale: Double) -> Bool { o.step.map { Double(o.small.left($0, Self.still(scale))) > 0.8 * Double(o.small.left(nil, Self.still(scale))) } ?? true }
    /// Whether the next one shows something else than the one before.
    func isCut(scale: Double) -> Bool { isCut(all[0], scale) }
    /// How many of the next pictures, `n` at most, are best made from the last one that is planned, with those between them made from both.
    mutating func group(_ n: Int, scale: Double) async -> Int {
        guard let last else { return 1 }
        known = [:]
        let still = Self.still(scale)
        var n = min(n, all.count, Self.most)
        if let cut = all[..<n].firstIndex(where: { isCut($0, scale) }) { n = max(cut, 1) }
        while n > 1 {
            let h = n / 2, pairs = [SIMD2(n - 1, -1), SIMD2(h - 1, -1), SIMD2(h - 1, n - 1), SIMD2(n - 1, h - 1)].filter { known[$0] == nil }
            let all = all, found = await each(pairs.count, workers) { k in
                let p = pairs[k], from = p[1] < 0 ? last : all[p[1]].small
                // All steps between them, one after the other.
                var way = [V](repeating: .zero, count: from.alone.count)
                for i in min(p[0], p[1]) + 1...max(p[0], p[1]) { if let s = all[i].step { for b in way.indices { way[b] = p[0] > p[1] ? way[b] &+ s.vectors[b] : way[b] &- s.vectors[b] } } }
                return all[p[0]].small.moved(from: from, way)
            }
            for (p, m) in zip(pairs, found) { known[p] = m }
            let far = known[SIMD2(n - 1, -1)]!, near = known[SIMD2(h - 1, -1)]!, back = known[SIMD2(h - 1, n - 1)]!, second = known[SIMD2(n - 1, h - 1)]!
            let end = all[n - 1].small, middle = all[h - 1].small, one = Double(end.left(far, still) + middle.between(last, near, end, back, still)), two = Double(middle.left(near, still) + end.left(second, still))
            // How much of the last picture is left, of what it would take alone.
            let part = Double(end.left(far, still)) / Double(max(end.left(nil, still), 1))
            // Where little is left anyway, small steps only look better, as they bring less than what is written.
            if part < 0.1 || one <= two, part < 0.65 { break }
            n = h
        }
        return n
    }
    /// How much finer the blocks of a picture should be than if nothing came of them, in steps: the more of what follows is made from them, the
    /// more it is worth.
    func worth(_ i: Int) -> [Double] {
        guard i < all.count else { return [] }
        var more = [Double](repeating: 0, count: all[i].small.alone.count)
        let wide = all[i].small.wide, high = all[i].small.high
        for k in (i + 1..<max(all.count, i + 1)).reversed() {
            guard let s = all[k].step else { continue }
            var next = [Double](repeating: 0, count: more.count)
            for b in more.indices {
                let alone = Double(all[k].small.alone[b]) + 64, part = max(1 - Double(s.costs[b]) / alone, 0)
                let x = min(max(b % wide + (Int(s.vectors[b].x) + 16) >> 5, 0), wide - 1), y = min(max(b / wide + (Int(s.vectors[b].y) + 16) >> 5, 0), high - 1)
                next[y * wide + x] += (alone + more[b]) * part
            }
            more = next
        }
        return more.indices.map { Maths.log2(1 + more[$0] / (Double(all[i].small.alone[$0]) + 64)) * 1.5 }
    }
    /// How much pictures take, each made from the one before if that helps.
    func effort(_ r: Range<Int>, isKey: Bool = false) -> Double { all[r].reduce(0) { $0 + Double($1.small.left(isKey ? nil : $1.step, 0)) } }
    /// The first `n` are planned.
    mutating func remove(_ n: Int) { last = all[n - 1].small; all.removeFirst(n) }
}

/// Does something for each of `n` numbers, on several cores.
private func each<T: Sendable>(_ n: Int, _ workers: Int, _ f: @escaping @Sendable (Int) -> T) async -> [T] {
    if workers == 1 || n < 2 { return (0..<n).map(f) }
    return await withTaskGroup(of: (Int, T).self) { group in
        var all = [T?](repeating: nil, count: n), begun = 0
        while begun < min(n, workers) { let i = begun; group.addTask { (i, f(i)) }; begun += 1 }
        while let (i, t) = await group.next() {
            all[i] = t
            if begun < n { let i = begun; group.addTask { (i, f(i)) }; begun += 1 }
        }
        return all.map { $0! }
    }
}
