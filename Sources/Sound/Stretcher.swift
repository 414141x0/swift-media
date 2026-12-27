// Sound/Stretcher.swift
// Makes sound faster or slower without making it higher or lower.

/// Plays a sound at another speed, in the same key.
///
/// It takes pieces of the sound that are as long as a few waves, and lays each over the end of the one before where both look most alike.
public struct Stretcher: ~Copyable {
    /// How many samples come out of a piece, how far around its place a better one is looked for, and how many channels there are.
    private let step: Int, reach: Int, channels: Int
    public let speed: Double
    /// Samples that were read, where in the sound they begin, and how loud all channels are together.
    private var known: [Float] = [], mono: [Float] = [], first: Int
    /// Where the piece before ends, and where the next one would be if it had to be exact.
    private var last: Int, place: Double
    private var isEnd = false

    /// - Parameters:
    ///   - rate: Samples in a second.
    ///   - speed: 2 is twice as fast.
    ///   - start: The sample of the reader that comes next.
    public init(rate: Int, channels: Int, speed: Double, start: Int = 0) {
        step = max(rate / 50, 8); reach = max(rate / 100, 4); self.channels = channels; self.speed = min(max(speed, 0.25), 8)
        first = start; last = start; place = Double(start)
    }

    /// Makes the next piece, a fiftieth of a second for each channel. It is empty at the end.
    public mutating func next(_ reader: inout SoundReader) -> [Float] {
        let ideal = Int(place), start = max(ideal - reach, 0), end = max(ideal + reach, last) + 2 * step
        // What is before both isn't needed any more.
        let gone = min(max(min(start, last) - first, 0), mono.count)
        if gone > step { known.removeFirst(gone * channels); mono.removeFirst(gone); first += gone }
        while first + mono.count < end, !isEnd {
            let want = max(end - first - mono.count, 4 * step)
            var more = [Float](repeating: 0, count: want * channels), span = more.mutableSpan
            let n = reader.read(into: &span)
            if n < want { isEnd = true }
            for i in 0..<n { var v: Float = 0; for c in 0..<channels { v += more[i &* channels &+ c] }; mono.append(v) }
            known += more[..<(n * channels)]
        }
        if ideal - first >= mono.count { return [] }
        // The end of the last piece goes on into what follows it in the sound. The next one begins where it looks like that.
        let best = place == Double(first) && last == first ? ideal : match(start, ideal + reach)
        var out = [Float](repeating: 0, count: step * channels)
        for i in 0..<step {
            let w = Float(i) / Float(step), up = w * w * (3 - 2 * w)
            for c in 0..<channels {
                let a = (last &+ i &- first) &* channels &+ c, b = (best &+ i &- first) &* channels &+ c
                out[i &* channels &+ c] = (a >= 0 && a < known.count ? known[a] : 0) * (1 - up) + (b >= 0 && b < known.count ? known[b] : 0) * up
            }
        }
        last = best + step
        place += Double(step) * speed
        return out
    }
    /// Where something begins that is most like what comes after the last piece.
    private func match(_ a: Int, _ b: Int) -> Int {
        let bytes = mono.span.bytes, count = mono.count, from = last - first
        func alike(_ at: Int) -> Float {
            guard at >= 0, at &+ step <= count, from >= 0, from &+ step <= count else { return -.infinity }
            var both = SIMD8<Float>.zero, own = both, i = 0
            while i &+ 8 <= step {
                let x = bytes.load(fromByteOffset: (at &+ i) &* 4, as: SIMD8<Float>.self), y = bytes.load(fromByteOffset: (from &+ i) &* 4, as: SIMD8<Float>.self)
                both += x * y; own += x * x; i &+= 8
            }
            let v = both.sum()
            return v * abs(v) / (own.sum() + 1e-9)
        }
        var best = (a + b) / 2, most = alike(best)
        for i in stride(from: a, through: b, by: 4) { let v = alike(i - first); if v > most { most = v; best = i } }
        for i in best - 3...best + 3 { let v = alike(i - first); if v > most { most = v; best = i } }
        return best
    }
}
