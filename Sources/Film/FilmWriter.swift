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
    fileprivate struct Job: Sendable { let picture: FilmPicture, scale: Int, before: Frame?, number: Int, keyNumber: Int, frame: Frame, written: Written }
    fileprivate final class Written: Sendable {
        final class Bytes: Sendable { let all: [UInt8]; init(_ a: [UInt8]) { all = a } }
        let bytes = AtomicLazyReference<Bytes>()
    }

    /// Writes all pictures that `next` gives away until there are none, on several cores.
    /// - Parameters:
    ///   - workers: How many pictures are in work at once.
    ///   - next: Is given the number of the picture that is wanted.
    public func write(workers: Int = 8, _ next: (Int) async throws -> FilmPicture?) async throws -> (track: MovieTrack, data: [UInt8]) {
        // Rates such as 29.97 are exact only in units of 1001.
        let isOdd = (picturesPerSecond * 1.001 - (picturesPerSecond * 1.001).rounded()).magnitude < 0.0005 && picturesPerSecond != picturesPerSecond.rounded()
        let units = isOdd ? 1001 : 1000, count = isOdd ? Int((picturesPerSecond * 1.001).rounded()) * 1000 : Int((picturesPerSecond * 1000).rounded())
        var colors = PictureColors()
        colors.primaries = 1; colors.transfer = 1; colors.matrix = 1
        guard width > 0, height > 0, width & 1 == 0, height & 1 == 0, width <= 8192, height <= 8192, count > 0 else { throw MediaError.unsupported }
        var track = MovieTrack(), data: [UInt8] = []
        let first = try await next(0)
        if case .decoded(let d)? = first?.content { colors = d.colors }
        let heads = try H264Heads(width: width, height: height, rate: (count, units), colors: colors), queue = WorkQueue<Job>()
        track.kind = .picture; track.codec = "avc1"; track.configuration = heads.configuration; track.scale = count
        track.size = SIMD2(width, height); track.shownSize = SIMD2(Double(width), Double(height))
        try await withThrowingDiscardingTaskGroup { group in
            for _ in 0..<max(workers, 1) { group.addTask { await Self.work(heads, queue) } }
            do {
                var rate = Rate(self), waiting: [Job] = [], before: Frame?, picture = first, i = 0, sinceKey = 0
                while !Task.isCancelled {
                    if let p = picture {
                        guard p.width == width, p.height == height else { throw MediaError.unsupported }
                        let isKey = sinceKey == 0, frame = Frame(heads.filmRead.layout, number: Int32(truncatingIfNeeded: i), order: i)
                        let j = Job(picture: p, scale: rate.scale(isKey: isKey), before: isKey ? nil : before, number: sinceKey, keyNumber: i / max(keyDistance, 1), frame: frame, written: Written())
                        waiting.append(j); await queue.add(j)
                        before = frame; i += 1; sinceKey = (sinceKey + 1) % max(keyDistance, 1)
                    }
                    if waiting.isEmpty { break }
                    if picture == nil || waiting.count > max(workers, 1) {
                        let j = waiting.removeFirst()
                        await j.frame.wait(for: j.frame.layout.count - 1)
                        guard let b = j.written.bytes.load()?.all else { throw MediaError.damaged }
                        let isKey = j.before == nil, time = track.samples.count * units
                        track.samples.append(MovieSample(offset: data.count, size: b.count + 4, time: time, shown: time, duration: units, isKey: isKey))
                        for k in 0..<4 { data.append(UInt8(truncatingIfNeeded: b.count >> (24 - 8 * k))) }
                        data += b
                        rate.add(b.count * 8, isKey: isKey, scale: j.scale)
                    }
                    if picture != nil { picture = try await next(i) }
                }
            } catch { await queue.close(); throw error }
            await queue.close()
        }
        return (track, data)
    }
    @concurrent private static func work(_ heads: H264Heads, _ queue: WorkQueue<Job>) async {
        let writer = Home(H264Writer(heads))
        while let j = await queue.next() {
            await writer.value.write(FilmNumbers(j.picture), scale: j.scale, before: j.before, number: j.number, keyNumber: j.keyNumber, into: j.frame) { _ = j.written.bytes.storeIfNil(Written.Bytes($0)) }
        }
    }

    /// Decides how coarse pictures have to be.
    private struct Rate {
        private let bits: Double?, distance: Double
        /// How coarse pictures are, and how many bits those that are done have too many.
        private var scale: Double, debt = 0.0, mean = 0.0

        init(_ w: FilmWriter) {
            scale = 44 - 30 * min(max(w.quality, 0), 1); distance = Double(max(w.keyDistance, 1))
            bits = w.bitsPerSecond.map { Double($0) / max(w.picturesPerSecond, 1) }
        }
        /// Pictures that stand for themselves are finer, as others are made from them.
        func scale(isKey: Bool) -> Int { min(max(Int((isKey ? scale - 3 : scale).rounded()), 1), 51) }
        mutating func add(_ n: Int, isKey: Bool, scale s: Int) {
            guard let bits else { return }
            debt += Double(n) - bits
            // How many bits it would have taken as it is now. Six steps coarser is about half as many.
            let now = Double(n) * Maths.exp2((Double(s) - scale) / 6) / (isKey ? 4 : 1)
            mean = mean == 0 ? now : mean * 0.8 + now * 0.2
            let wanted = max(bits - debt / 30, bits / 4), step = 6 * Maths.log2(max(mean, 1) / wanted)
            scale = min(max(scale + min(max(step * 0.3, -1), 1), 8), 50)
        }
    }
}
