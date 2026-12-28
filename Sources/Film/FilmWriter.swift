// Film/FilmWriter.swift
// Makes films from pictures.

import MediaBits
public import Movies
import SIMDKit
import Synchronization
import _Concurrency

/// A picture that is to become part of a film.
public struct FilmPicture: Sendable {
    fileprivate enum Content: Sendable { case pixels([UInt8]), decoded(Picture) }
    fileprivate let content: Content
    public let width: Int, height: Int
    /// Pixels row by row, each as red, green, blue and one more that isn't used.
    public init(pixels: [UInt8], width: Int, height: Int) {
        precondition(width > 0 && height > 0 && pixels.count == width * height * 4, "Every pixel has four bytes")
        content = .pixels(pixels); self.width = width; self.height = height
    }
    /// A picture of another film.
    public init(_ p: Picture) { content = .decoded(p); width = p.width; height = p.height }
}

/// The numbers of a picture, up to whole blocks of 16 by 16 pixels: brightness for each, and both colours for four at a time.
struct FilmNumbers: Sendable {
    var y: [UInt8], u: [UInt8], v: [UInt8]

    init(_ p: FilmPicture) {
        let stride = (p.width + 15) & ~15, high = (p.height + 15) & ~15
        switch p.content {
        case .decoded(let d):
            y = Self.filled(d.brightness, d.width, d.height, stride, high)
            u = Self.filled(d.blueness, (d.width + 1) / 2, (d.height + 1) / 2, stride / 2, high / 2); v = Self.filled(d.redness, (d.width + 1) / 2, (d.height + 1) / 2, stride / 2, high / 2)
        case .pixels(let d):
            y = [UInt8](repeating: 0, count: stride * high); u = [UInt8](repeating: 0, count: stride * high / 4); v = u
            Self.convert(d, p.width, p.height, stride, &y, &u, &v)
            Self.fill(&y, p.width, p.height, stride, high); Self.fill(&u, (p.width + 1) / 2, (p.height + 1) / 2, stride / 2, high / 2); Self.fill(&v, (p.width + 1) / 2, (p.height + 1) / 2, stride / 2, high / 2)
        }
    }
    private static func filled(_ d: [UInt8], _ w: Int, _ h: Int, _ stride: Int, _ high: Int) -> [UInt8] {
        if w == stride, h == high { return d }
        var all: [UInt8] = []
        all.reserveCapacity(stride * high)
        for r in 0..<high { let k = min(r, h - 1) * w; all += d[k..<k + w]; for _ in w..<stride { all.append(d[k + w - 1]) } }
        return all
    }
    /// What is missing looks like the nearest edge, which takes the fewest bits.
    private static func fill(_ d: inout [UInt8], _ w: Int, _ h: Int, _ stride: Int, _ high: Int) {
        if w < stride { for r in 0..<h { let v = d[r * stride + w - 1]; for i in w..<stride { d[r * stride + i] = v } } }
        for r in h..<max(high, h) { for i in 0..<stride { d[r * stride + i] = d[(h - 1) * stride + i] } }
    }
    /// From red, green and blue, with the weights that high definition has.
    private static func convert(_ d: [UInt8], _ w: Int, _ h: Int, _ stride: Int, _ y: inout [UInt8], _ u: inout [UInt8], _ v: inout [UInt8]) {
        typealias I = SIMD8<Int32>
        typealias S = SIMD8<UInt16>
        let s = d.span.bytes, room = w + 24
        var ys = y.mutableSpan, us = u.mutableSpan, vs = v.mutableSpan
        var yb = ys.mutableBytes, ub = us.mutableBytes, vb = vs.mutableBytes
        // Both rows that share a colour, added up: red, green and blue, each with one more pixel before the first.
        var sums = [UInt16](repeating: 0, count: 3 * room), last = [UInt8](repeating: 0, count: 32)
        @inline(__always) func narrow(_ v: I) -> SIMD8<UInt8> { SIMD8<UInt8>(clamping: SIMD8<UInt16>(clamping: v)) }
        for y in 0..<(h + 1) / 2 * 2 {
            let from = min(y, h - 1) * w * 4, isSecond = y & 1 == 1
            var m = sums.mutableSpan, x = 0
            while x < w {
                let p: SIMD32<UInt8>
                if x &+ 8 <= w { p = s.load(fromByteOffset: from &+ x &* 4, as: SIMD32<UInt8>.self) } else {
                    for i in 0..<8 { for c in 0..<4 { last[i * 4 + c] = d[from + min(x + i, w - 1) * 4 + c] } }
                    p = last.span.bytes.load(fromByteOffset: 0, as: SIMD32<UInt8>.self)
                }
                let even = p.evenHalf, r = S(truncatingIfNeeded: even.evenHalf), b = S(truncatingIfNeeded: even.oddHalf), g = S(truncatingIfNeeded: p.oddHalf.evenHalf)
                let bright = I(truncatingIfNeeded: r) &* 11966 &+ I(truncatingIfNeeded: g) &* 40254 &+ I(truncatingIfNeeded: b) &* 4064
                if y < h {
                    let v = narrow((bright &+ (16 << 16 + 1 << 15)) &>> 16), at = y &* stride &+ x
                    if x &+ 8 <= stride { yb.storeBytes(of: v, toByteOffset: at, as: SIMD8<UInt8>.self) }
                }
                var o = m.mutableBytes
                @inline(__always) func add(_ v: S, _ c: Int, _ o: inout MutableRawSpan) {
                    let i = (c &* room &+ 1 &+ x) &* 2
                    o.storeBytes(of: isSecond ? v &+ o.bytes.load(fromByteOffset: i, as: S.self) : v, toByteOffset: i, as: S.self)
                }
                add(r, 0, &o); add(g, 1, &o); add(b, 2, &o)
                x &+= 8
            }
            guard isSecond else { continue }
            for c in 0..<3 { m[c * room] = m[c * room + 1]; for i in w + 1..<w + 10 { m[c * room + i] = m[c * room + w] } }
            // Colours are where every other pixel is, and have some of those at both sides.
            let all = m.span.bytes
            x = 0
            while x < (w + 1) / 2 {
                @inline(__always) func mean(_ c: Int) -> I {
                    let i = (c &* room &+ 2 &* x) &* 2, a = all.load(fromByteOffset: i, as: SIMD16<UInt16>.self), b = all.load(fromByteOffset: i &+ 4, as: SIMD16<UInt16>.self)
                    return I(truncatingIfNeeded: a.evenHalf &+ a.oddHalf &* 2 &+ b.evenHalf)
                }
                let r = mean(0), g = mean(1), b = mean(2), half: Int32 = 128 << 19 + 1 << 18
                let u = narrow((b &* 28784 &- r &* 6596 &- g &* 22188 &+ half) &>> 19), v = narrow((r &* 28784 &- g &* 26145 &- b &* 2639 &+ half) &>> 19), at = y / 2 &* stride / 2 &+ x
                if x &+ 8 <= stride / 2 { ub.storeBytes(of: u, toByteOffset: at, as: SIMD8<UInt8>.self); vb.storeBytes(of: v, toByteOffset: at, as: SIMD8<UInt8>.self) }
                x &+= 8
            }
        }
    }
}

/// Writes films as ITU-T H.264, which everything can play. `MovieWriter` makes a file of what comes out.
///
///     var film = FilmWriter(width: 1920, height: 1080)
///     let track = try await film.write { i in i < 300 ? draw(i) : nil }
///     var movie = MovieWriter()
///     movie.add(track.track, from: track.data)
///     let file = movie.file()
public struct FilmWriter: Sendable {
    public let width: Int, height: Int
    /// How many pictures are shown in a second.
    public var picturesPerSecond = 30.0
    /// From 0 for the smallest film to 1 for one in which nothing can be seen to be missing.
    public var quality = 0.6
    /// How many bits a second may take. With this, `quality` is only where it begins.
    public var bitsPerSecond: Int?
    /// After how many pictures one stands for itself, so that a film can be seen from there on.
    public var keyDistance = 120

    public init(width: Int, height: Int) { self.width = width; self.height = height }

    /// What one picture is written from.
    fileprivate struct Job: Sendable { let picture: FilmNumbers, step: Plan.Step, base: Double, written: Written
        /// Pictures between two others are done much faster than those, and would only wait for them.
        var isReady: Bool { let o = step.order; return o.after.map { [$0, o.before!].allSatisfy { $0.count == $0.layout.count } } ?? true }
    }
    fileprivate final class Written: Sendable {
        final class Bytes: Sendable { let all: [UInt8]; init(_ a: [UInt8]) { all = a } }
        let bytes = AtomicLazyReference<Bytes>()
    }

    /// Writes all pictures that `wanted` gives away until there are none, on several cores.
    /// - Parameters:
    ///   - workers: How many pictures are in work at once.
    ///   - wanted: Is given the number of the picture that is wanted, which come one after the other.
    public func write(workers: Int = 8, _ wanted: (Int) async throws -> FilmPicture?) async throws -> (track: MovieTrack, data: [UInt8]) {
        // Rates such as 29.97 are exact only in units of 1001.
        let isOdd = (picturesPerSecond * 1.001 - (picturesPerSecond * 1.001).rounded()).magnitude < 0.0005 && picturesPerSecond != picturesPerSecond.rounded()
        let units = isOdd ? 1001 : 1000, count = isOdd ? Int((picturesPerSecond * 1.001).rounded()) * 1000 : Int((picturesPerSecond * 1000).rounded())
        var colors = PictureColors()
        colors.primaries = 1; colors.transfer = 1; colors.matrix = 1
        guard width > 0, height > 0, width & 1 == 0, height & 1 == 0, width <= 8192, height <= 8192, count > 0 else { throw MediaError.unsupported }
        var track = MovieTrack(), data: [UInt8] = []
        let first = try await wanted(0)
        if case .decoded(let d)? = first?.content { colors = d.colors }
        let heads = try H264Heads(width: width, height: height, rate: (count, units), colors: colors), queue = WorkQueue<Job> { $0.isReady }
        track.kind = .picture; track.codec = "avc1"; track.configuration = heads.configuration; track.scale = count
        track.size = SIMD2(width, height); track.shownSize = SIMD2(Double(width), Double(height))
        try await withThrowingDiscardingTaskGroup { group in
            for _ in 0..<max(workers, 1) { group.addTask { await Self.work(heads, queue) } }
            do {
                var rate = Rate(self), plan = Plan(heads.filmRead.layout, keyDistance: keyDistance), waiting: [Job] = []
                var ahead = Lookahead(workers: workers), next = [first].compactMap { $0 }, count = next.count, isMore = first != nil, isComing = false
                let looks = WorkQueue<[Lookahead.One]>()
                while !Task.isCancelled {
                    // The next few are looked at while others are written.
                    if isMore, !isComing {
                        while next.count < Lookahead.most, let p = try await wanted(count) { next.append(p); count += 1 }
                        guard next.allSatisfy({ $0.width == width && $0.height == height }) else { throw MediaError.unsupported }
                        isMore = next.count == Lookahead.most; isComing = !next.isEmpty
                        if isComing { group.addTask { [next, latest = ahead.latest] in await looks.add(Lookahead.look(at: next, after: latest, workers: workers)) } }
                        next = []
                    }
                    if isComing, ahead.all.count < Lookahead.most * 2 { ahead.add(await looks.next() ?? []); isComing = false; continue }
                    if !ahead.all.isEmpty {
                        let from = plan.count, isKey = plan.isKey(ahead.isCut(scale: rate.scale)), n = isKey ? 1 : await ahead.group(plan.left, scale: rate.scale)
                        rate.plan(n, isKey: isKey, ahead)
                        for s in plan.next(n, isKey: isKey, ahead) {
                            let j = Job(picture: ahead.all[s.place - from].numbers, step: s, base: rate.scale, written: Written())
                            waiting.append(j); await queue.add(j)
                        }
                        ahead.remove(n)
                    }
                    if waiting.isEmpty { break }
                    while waiting.count > (ahead.all.isEmpty && !isMore ? 0 : workers > 1 ? workers * 4 : 1) {
                        let j = waiting.removeFirst()
                        await j.step.frame.wait(for: heads.filmRead.layout.count - 1)
                        guard let b = j.written.bytes.load()?.all else { throw MediaError.damaged }
                        track.samples.append(MovieSample(offset: data.count, size: b.count + 4, time: track.samples.count * units, shown: j.step.place * units, duration: units, isKey: j.step.kind == .key))
                        for k in 0..<4 { data.append(UInt8(truncatingIfNeeded: b.count >> (24 - 8 * k))) }
                        data += b
                        rate.add(b.count * 8)
                    }
                }
            } catch { await queue.close(); throw error }
            await queue.close()
        }
        return (track, data)
    }
    @concurrent private static func work(_ heads: H264Heads, _ queue: WorkQueue<Job>) async {
        let writer = Home(H264Writer(heads))
        while let j = await queue.next() {
            let s = min(max(Int((j.base + j.step.kind.coarser).rounded()), 1), 51)
            await writer.value.write(j.picture, scale: s, j.step.order, into: j.step.frame) { _ = j.written.bytes.storeIfNil(Written.Bytes($0)) }
        }
    }

    /// What a picture is for.
    fileprivate enum Kind {
        /// It stands for itself, or is made from one before, or from one before and one after it, and others from it, or none.
        case key, next, middle, between
        /// How much coarser than others a picture is. The more are made from it, the finer it is.
        var coarser: Double { switch self { case .key: -1; case .next: 0; case .middle: 0; case .between: 1 } }
    }
    /// Decides which pictures are made from which others, and which are written first.
    fileprivate struct Plan {
        struct Step { let place: Int, kind: Kind, order: H264Order, frame: Frame }
        private struct Kept { let place: Int, number: Int, span: Int, frame: Frame }
        private let layout: PictureLayout, distance: Int
        /// How many pictures are planned, and which of those others can still be made from.
        private(set) var count = 0
        private var kept: [Kept] = [], key = 0, keys = 0, number = 0

        init(_ l: PictureLayout, keyDistance: Int) { layout = l; distance = max(keyDistance, 1) }

        /// How many pictures can follow until one has to stand for itself, and whether the next one does.
        /// - Parameter isCut: Whether it shows something else than the one before. If that happens all the time, it isn't worth it.
        var left: Int { distance - (count - key) }
        func isKey(_ isCut: Bool) -> Bool { count == 0 || left == 0 || isCut && count - key >= 10 }
        /// Plans the next `n` pictures, in the order in which they are written.
        mutating func next(_ n: Int, isKey: Bool, _ ahead: Lookahead) -> [Step] {
            if isKey {
                if count > 0 { keys += 1 }
                key = count; number = 1; count += 1
                let f = Frame(layout, number: Int32(truncatingIfNeeded: key), order: 0)
                kept = [Kept(place: key, number: 0, span: 0, frame: f)]
                return [Step(place: key, kind: .key, order: H264Order(worth: ahead.worth(0), keyNumber: keys), frame: f)]
            }
            let last = count - 1, end = last + n
            var parts = [(place: end, before: last, after: last, kind: Kind.next)]
            Self.split(last, end, &parts)
            count = end + 1
            // How far nearly all blocks have moved up or down.
            let far = ahead.moved(n - 1, since: -1).map { Int($0.y.magnitude) }.sorted(), reach = far.isEmpty ? 0 : far[far.count * 99 / 100]
            return parts.indices.map { i in
                let p = parts[i], isBetween = p.after > p.place, before = kept.first { $0.place == p.before }!, after = kept.first { $0.place == p.after }!
                var o = H264Order(before: before.frame, after: isBetween ? after.frame : nil, isReference: p.kind != .between, number: number, shown: p.place - key)
                let from = isBetween ? after : before
                if from.span > 0 { o.pace = SIMD2(p.place - p.before, isBetween ? p.place - p.after : 0) &* 256 / from.span }
                o.ways = [ahead.moved(p.place - last - 1, since: p.before - last - 1), isBetween ? ahead.moved(p.place - last - 1, since: p.after - last - 1) : []]
                o.reach = min(max(reach >> (isBetween ? 1 : 0) + 24, 44), 240)
                if !isBetween { o.worth = ahead.worth(n - 1) }
                if !isBetween, kept.last!.place != p.before { o.way = number - before.number }
                let f = Frame(layout, number: Int32(truncatingIfNeeded: p.place), order: o.shown * 2)
                if o.isReference {
                    let isNeeded = { (k: Kept) in k.place == end || parts[(i + 1)...].contains { $0.before == k.place || $0.after == k.place } }
                    o.dropped = kept.filter { !isNeeded($0) }.map { number - $0.number }
                    kept.removeAll { !isNeeded($0) }
                    kept.append(Kept(place: p.place, number: number, span: p.place - p.before, frame: f)); number += 1
                }
                return Step(place: p.place, kind: p.kind, order: o, frame: f)
            }
        }
        /// What is between two pictures: the middle first, from which what is on both sides is made as well.
        private static func split(_ a: Int, _ b: Int, _ parts: inout [(place: Int, before: Int, after: Int, kind: Kind)]) {
            guard b - a > 1 else { return }
            if b - a == 3 { for i in 1...2 { parts.append((a + i, a, b, .between)) }; return }
            let m = (a + b) / 2
            parts.append((m, a, b, b - a > 2 ? .middle : .between))
            split(a, m, &parts); split(m, b, &parts)
        }
    }

    /// Decides how coarse pictures have to be.
    private struct Rate {
        /// Pictures that were planned together: what they seemed to take, how coarse they are, and how many aren't done and what the others took.
        private struct Open { let effort: Double, scale: Double, isKey: Bool; var left: Int, bits = 0.0 }
        /// How many bits an effort of 1 takes, for each scale, as a power of 2. That often isn't a straight line: from some scale on, there is noise.
        private struct Law {
            var all: [Double]
            init(_ first: Double) { all = (0...51).map { first - Double($0) / 6 } }
            func bits(_ effort: Double, _ scale: Double) -> Double { let i = min(max(Int(scale), 0), 50), part = scale - Double(i); return effort * Maths.exp2(all[i] * (1 - part) + all[i + 1] * part) }
            /// Learns what was found, for scales near that one too.
            mutating func learn(_ effort: Double, _ scale: Double, _ bits: Double) {
                guard effort > 0 else { return }
                let i = Int(scale.rounded()), change = min(max(Maths.log2(max(bits, 1) / self.bits(effort, scale)), -4), 4) * 0.7
                for k in all.indices { all[k] += change * max(1 - Double(abs(k - i)) / 10, 0) }
                // Coarser ones never take more.
                for k in (0..<i).reversed() { all[k] = max(all[k], all[k + 1] + 0.05) }
                for k in i + 1..<max(all.count, i + 1) { all[k] = min(all[k], all[k - 1] - 0.05) }
            }
        }

        private let bits: Double?, distance: Double
        /// How coarse pictures are.
        private(set) var scale: Double
        /// How many bits those that are done have too many, and what pictures take that stand for themselves, and others.
        private var debt = 0.0, laws = [Law(2.6), Law(1.6)], open: [Open] = [], keyEffort = 0.0, isFirst = true

        init(_ w: FilmWriter) {
            scale = 44 - 30 * min(max(w.quality, 0), 1)
            bits = w.bitsPerSecond.map { Double($0) / max(w.picturesPerSecond, 1) }
            distance = Double(min(max(w.keyDistance, 1), 60))
        }
        /// The next `n` pictures are begun.
        mutating func plan(_ n: Int, isKey: Bool, _ ahead: Lookahead) {
            guard let bits else { return }
            if isKey { keyEffort = ahead.effort(0..<1, isKey: true) }
            let next = (isKey ? 1 : 0)..<ahead.all.count, mean = next.isEmpty ? 0 : ahead.effort(next) / Double(next.count)
            // What is on its way will take about what it seemed to.
            let owed = debt + open.reduce(0) { $0 + max(laws[$1.isKey ? 0 : 1].bits($1.effort, $1.scale) - $1.bits, 0) }, wanted = min(max(bits - owed / 60, bits / 3), bits * 1.5)
            var now = 8.0
            while now < 50, laws[0].bits(keyEffort, now) / distance + laws[1].bits(mean, now) > wanted { now += 0.25 }
            scale = isFirst ? now : scale + min(max((now - scale) * 0.5, -2), 3)
            isFirst = false; debt -= bits * Double(n)
            open.append(Open(effort: isKey ? keyEffort : ahead.effort(0..<n), scale: scale, isKey: isKey, left: n))
        }
        /// The next picture is done, and took `n` bits.
        mutating func add(_ n: Int) {
            guard bits != nil else { return }
            debt += Double(n); open[0].bits += Double(n); open[0].left -= 1
            if open[0].left > 0 { return }
            let o = open.removeFirst()
            laws[o.isKey ? 0 : 1].learn(o.effort, o.scale, o.bits)
        }
    }
}
