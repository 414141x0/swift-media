// Sound/FLACWriter.swift
// Makes sound smaller without losing anything: what can be guessed from what came before isn't written.

import MediaBits
import Parallel
import SIMDKit
internal import _Concurrency

extension Samples {
    /// A FLAC file. What is finer than its depth is rounded, and all else comes back as it was.
    public func flac(_ depth: FLACDepth = .int16) -> [UInt8] {
        let all = whole(depth), n = FLACWriter.count(count)
        var frames = [[UInt8]](), writer = FLACWriter(channels: channels, bits: depth.rawValue)
        for i in 0..<n { frames.append(writer.write(all, i)) }
        return Self.file(frames, Self.head(frames, FLACWriter.sum(all, depth.rawValue / 8), self, depth))
    }
    /// The same, made on several cores.
    public func concurrentFLAC(_ depth: FLACDepth = .int16) async -> [UInt8] {
        let (head, frames) = await concurrentFrames(depth)
        return Self.file(frames, head)
    }
    func concurrentFrames(_ depth: FLACDepth) async -> (head: [UInt8], frames: [[UInt8]]) {
        let all = whole(depth), n = FLACWriter.count(count), channels = channels
        async let sum = FLACWriter.sum(all, depth.rawValue / 8)
        let parts = await (0..<(n + 31) / 32).concurrentMap { k in
            var writer = FLACWriter(channels: channels, bits: depth.rawValue)
            return (k * 32..<min(k * 32 + 32, n)).map { writer.write(all, $0) }
        }
        let frames = parts.flatMap { $0 }
        return (Self.head(frames, await sum, self, depth), frames)
    }
    /// How exact a FLAC file is.
    public enum FLACDepth: Int, Sendable { case int16 = 16, int24 = 24 }

    private func whole(_ depth: FLACDepth) -> [Int32] {
        typealias F = SIMD8<Float>
        let scale = Float(1 << (depth.rawValue - 1)), low = F(repeating: -scale), high = F(repeating: scale - 1), n = values.count
        // What isn't a number becomes the lowest one.
        @inline(__always) func rounded(_ v: F) -> SIMD8<Int32> { let w = v * scale; return low.replacing(with: w, where: w .>= low).lesser(high).nearest }
        return [Int32](capacity: n + 8) { out in
            let d = values.span.bytes
            var i = 0
            while i &+ 8 <= n { let v = rounded(d.load(fromByteOffset: i &* 4, as: F.self)); for k in 0..<8 { out.append(v[k]) }; i &+= 8 }
            while i < n { out.append(rounded(F(repeating: values[i]))[0]); i &+= 1 }
        }
    }
    /// What a file says before its frames.
    private static func head(_ frames: [[UInt8]], _ sum: [UInt8], _ s: Samples, _ depth: FLACDepth) -> [UInt8] {
        var b = BitWriter()
        b.put(0x80, 8); b.put(34, 24); b.put(FLACWriter.size, 16); b.put(FLACWriter.size, 16)
        b.put(frames.reduce(0xFF_FFFF) { min($0, $1.count) }, 24); b.put(frames.reduce(0) { max($0, $1.count) }, 24)
        b.put(s.rate, 20); b.put(s.channels - 1, 3); b.put(depth.rawValue - 1, 5); b.put(s.count >> 32, 4); b.put(s.count, 32)
        return b.bytes + sum
    }
    private static func file(_ frames: [[UInt8]], _ head: [UInt8]) -> [UInt8] {
        var all: [UInt8] = [0x66, 0x4C, 0x61, 0x43] + head
        all.reserveCapacity(frames.reduce(42) { $0 + $1.count })
        for f in frames { all += f }
        return all
    }
}

struct FLACWriter: ~Copyable {
    static let size = 4096, most = 12
    static func count(_ n: Int) -> Int { (n + size - 1) / size }
    private let channels: Int, bits: Int
    private var window: [Float] = []

    /// How one channel of a frame is guessed: from none before it, by differences, or by weights for those before it.
    private struct Guess { var order = 0, isFixed = true, shift = 0, weights = InlineArray<12, Int32>(repeating: 0), cost = Int.max }

    init(channels: Int, bits: Int) {
        precondition(1...8 ~= channels, "FLAC has up to eight channels")
        self.channels = channels; self.bits = bits
    }

    /// Writes one frame. All samples of all channels are in `all`.
    mutating func write(_ all: [Int32], _ number: Int) -> [UInt8] {
        let first = number * Self.size, n = min(Self.size, all.count / channels - first)
        var x = [[Int32]](), kind = channels - 1
        for c in 0..<channels { x.append([Int32](capacity: n) { out in let s = all.span; for i in 0..<n { out.append(s[(first &+ i) &* channels &+ c]) } }) }
        if channels == 2 {
            // Two channels are often alike. Then one of them and the difference are smaller.
            let l = x[0], r = x[1]
            let middle = [Int32](capacity: n) { out in let a = l.span, b = r.span; for i in 0..<n { out.append((a[i] &+ b[i]) &>> 1) } }
            let side = [Int32](capacity: n) { out in let a = l.span, b = r.span; for i in 0..<n { out.append(a[i] &- b[i]) } }
            let a = Self.roughness(l), b = Self.roughness(r), m = Self.roughness(middle), s = Self.roughness(side), least = min(a + b, a + s, s + b, m + s)
            if least < a + b { if least == a + s { kind = 8; x[1] = side } else if least == s + b { kind = 9; x[0] = side } else { kind = 10; x = [middle, side] } }
        }
        var b = BitWriter(capacity: n * channels * bits / 12 + 64)
        b.put(0xFFF8, 16); b.put(n == Self.size ? 12 : 7, 4); b.put(0, 4); b.put(kind, 4); b.put(bits == 16 ? 4 : 6, 3); b.put(0, 1)
        if number < 128 { b.put(number, 8) } else {
            // As text has it: the first byte says how many follow, each with six bits.
            let more = number < 1 << 11 ? 1 : number < 1 << 16 ? 2 : number < 1 << 21 ? 3 : number < 1 << 26 ? 4 : 5
            b.put(0xFF << (7 - more) & 0xFF | number >> (6 * more), 8)
            for k in (0..<more).reversed() { b.put(0x80 | number >> (6 * k) & 63, 8) }
        }
        if n != Self.size { b.put(n - 1, 16) }
        var sum: UInt8 = 0
        for v in b.bytes { sum ^= v; for _ in 0..<8 { sum = sum &<< 1 ^ (sum & 128 != 0 ? 7 : 0) } }
        b.put(Int(sum), 8)
        for c in 0..<channels { part(&b, x[c], bits + (kind == 8 && c == 1 || kind == 9 && c == 0 || kind == 10 && c == 1 ? 1 : 0)) }
        b.align()
        b.put(Self.check(b.bytes), 16)
        return b.bytes
    }
    private static func check(_ d: [UInt8]) -> Int {
        let all = table, d = d.span, table = all.span
        var crc: UInt32 = 0
        for i in 0..<d.count { crc = crc &<< 8 & 0xFFFF ^ table[Int(crc &>> 8 ^ UInt32(d[i])) & 255] }
        return Int(crc)
    }
    private static let table: [UInt32] = (0..<256).map { i in var v = UInt32(i) << 8; for _ in 0..<8 { v = v << 1 ^ (v & 0x8000 != 0 ? 0x8005 : 0) }; return v & 0xFFFF }

    /// How much sound changes from sample to sample, which is about how large it will be.
    private static func roughness(_ x: [Int32]) -> Int {
        let d = x.span.bytes, n = x.count
        var s = SIMD8<Int64>.zero, i = 2
        while i &+ 8 <= n {
            let a = d.load(fromByteOffset: i &* 4, as: SIMD8<Int32>.self), b = d.load(fromByteOffset: (i &- 1) &* 4, as: SIMD8<Int32>.self), c = d.load(fromByteOffset: (i &- 2) &* 4, as: SIMD8<Int32>.self)
            s &+= SIMD8<Int64>(truncatingIfNeeded: (a &- 2 &* b &+ c).magnitudes); i &+= 8
        }
        return Int(s.wrappedSum())
    }

    // MARK: - One channel

    private mutating func part(_ b: inout BitWriter, _ x: [Int32], _ depth: Int) {
        let n = x.count
        if x.allSatisfy({ $0 == x[0] }) { b.put(0, 8); b.put(Int(x[0]), depth); return }
        var best = Guess(), rest = [Int32](repeating: 0, count: n), other = rest, partitions: [Int] = []
        if n > 32 {
            for g in [differences(x), weights(x, depth)] where g.order >= 0 {
                guard Self.rest(x, g, &other) else { continue }
                let (cost, p) = Self.cost(other, g.order, depth, g)
                if cost < best.cost { best = g; best.cost = cost; swap(&rest, &other); partitions = p }
            }
        }
        if best.cost >= n * depth { b.put(2, 8); for v in x { b.put(Int(v), depth) }; return }
        b.put((best.isFixed ? 8 + best.order : 31 + best.order) << 1, 8)
        for i in 0..<best.order { b.put(Int(x[i]), depth) }
        if !best.isFixed { b.put(Self.precision - 1, 4); b.put(best.shift, 5); for i in 0..<best.order { b.put(Int(best.weights[i]), Self.precision) } }
        // Each stretch has its own number of bits that are written as they are. What is above them is as many zeros.
        let isLarge = partitions.contains { $0 > 14 }, order = partitions.count.trailingZeroBitCount, size = n >> order, r = rest.span
        b.put(isLarge ? 1 : 0, 2); b.put(order, 4)
        for (k, low) in partitions.enumerated() {
            b.put(low, isLarge ? 5 : 4)
            for i in max(k * size, best.order)..<(k + 1) * size {
                let v = UInt32(bitPattern: r[i] &<< 1 ^ r[i] &>> 31), zeros = Int(v &>> UInt32(low)), last = 1 &<< low | Int(v) & (1 &<< low &- 1)
                if zeros &+ low < 32 { b.put(last, zeros &+ low &+ 1); continue }
                var z = zeros
                while z > 32 { b.put(0, 32); z -= 32 }
                b.put(0, z); b.put(last, low + 1)
            }
        }
    }
    /// How far the guesses are off. Returns false if that is more than there is room for.
    private static func rest(_ x: [Int32], _ g: Guess, _ out: inout [Int32]) -> Bool {
        let s = x.span, n = x.count
        var o = out.mutableSpan
        for i in 0..<g.order { o[i] = 0 }
        if g.isFixed {
            switch g.order {
            case 0: for i in 0..<n { o[i] = s[i] }
            case 1: for i in 1..<n { o[i] = s[i] &- s[i &- 1] }
            case 2: for i in 2..<n { o[i] = s[i] &- 2 &* s[i &- 1] &+ s[i &- 2] }
            case 3: for i in 3..<n { o[i] = s[i] &- 3 &* (s[i &- 1] &- s[i &- 2]) &- s[i &- 3] }
            default: for i in 4..<n { o[i] = s[i] &- 4 &* (s[i &- 1] &+ s[i &- 3]) &+ 6 &* s[i &- 2] &+ s[i &- 4] }
            }
            return true
        }
        let order = g.order, shift = Int64(g.shift)
        var largest: Int64 = 0
        if n > order {
            typealias I = SIMD4<Int64>
            let d = s.bytes
            var i = order
            // Four samples at a time, each weight for all of them.
            while i &+ 4 <= n {
                var sum = I.zero
                for k in 0..<order { sum &+= I(truncatingIfNeeded: d.load(fromByteOffset: (i &- 1 &- k) &* 4, as: SIMD4<Int32>.self)) &* Int64(g.weights[k]) }
                let v = I(truncatingIfNeeded: d.load(fromByteOffset: i &* 4, as: SIMD4<Int32>.self)) &- sum &>> shift
                largest |= v[0] ^ v[0] &>> 63 | v[1] ^ v[1] &>> 63 | v[2] ^ v[2] &>> 63 | v[3] ^ v[3] &>> 63
                for l in 0..<4 { o[i &+ l] = Int32(truncatingIfNeeded: v[l]) }
                i &+= 4
            }
            while i < n {
                var sum: Int64 = 0
                for k in 0..<order { sum &+= Int64(s[i &- 1 &- k]) &* Int64(g.weights[k]) }
                let v = Int64(s[i]) &- sum &>> shift
                largest |= v ^ v &>> 63; o[i] = Int32(truncatingIfNeeded: v)
                i &+= 1
            }
        }
        return largest < 1 << 30
    }
    /// How many bits it takes, and into how many stretches with how many low bits it is best cut.
    private static func cost(_ rest: [Int32], _ order: Int, _ depth: Int, _ g: Guess) -> (Int, [Int]) {
        let n = rest.count, r = rest.span
        var finest = min(n.trailingZeroBitCount, 6)
        while finest > 0, n >> finest <= order { finest -= 1 }
        let size = n >> finest
        var sums = [Int](repeating: 0, count: 1 << finest)
        for k in sums.indices { var s = 0, i = max(k * size, order); while i < (k + 1) * size { s &+= Int(UInt32(bitPattern: r[i] &<< 1 ^ r[i] &>> 31)); i &+= 1 }; sums[k] = s }
        var best = Int.max, partitions: [Int] = [], cut = finest
        while true {
            var all = 6, low: [Int] = []
            for (k, s) in sums.enumerated() {
                let m = n >> cut - (k == 0 ? order : 0)
                // The mean says nearly which is best. Those next to it may be better.
                var k = 0, least = Int.max
                let near = m > 0 && s > m ? Int.bitWidth - 1 - (s / m).leadingZeroBitCount : 0
                for t in max(near - 1, 0)...min(near + 1, 30) { let c = m * (t + 1) + s >> t; if c < least { least = c; k = t } }
                all += 4 + least; low.append(k)
            }
            if all < best { best = all; partitions = low }
            if cut == 0 { break }
            sums = (0..<sums.count / 2).map { sums[2 * $0] + sums[2 * $0 + 1] }; cut -= 1
        }
        return (best + 8 + order * depth + (g.isFixed ? 0 : 9 + order * precision), partitions)
    }
    /// The best of the guesses that only take differences.
    private func differences(_ x: [Int32]) -> Guess {
        typealias I = SIMD8<Int32>
        typealias L = SIMD8<UInt64>
        let d = x.span.bytes
        var a = 0, sums = InlineArray<5, L>(repeating: .zero), i = 4
        @inline(__always) func load(_ i: Int) -> I { d.load(fromByteOffset: i &* 4, as: I.self) }
        while i &+ 8 <= x.count {
            let s0 = load(i), s1 = load(i &- 1), s2 = load(i &- 2), s3 = load(i &- 3), s4 = load(i &- 4)
            sums[0] &+= L(truncatingIfNeeded: s0.magnitudes); sums[1] &+= L(truncatingIfNeeded: (s0 &- s1).magnitudes); sums[2] &+= L(truncatingIfNeeded: (s0 &- s1 &- s1 &+ s2).magnitudes)
            sums[3] &+= L(truncatingIfNeeded: (s0 &- (s1 &- s2) &* 3 &- s3).magnitudes); sums[4] &+= L(truncatingIfNeeded: (s0 &- (s1 &+ s3) &* 4 &+ s2 &* 6 &+ s4).magnitudes)
            i &+= 8
        }
        var least = sums[0].wrappedSum()
        for k in 1..<5 { let s = sums[k].wrappedSum(); if s < least { least = s; a = k } }
        return Guess(order: a)
    }

    private static let precision = 14
    /// Weights with which what comes next is guessed best, found from how alike the sound is to itself a few samples before.
    private mutating func weights(_ x: [Int32], _ depth: Int) -> Guess {
        let n = x.count
        if window.count != n { window = (0..<n).map { let t = 2 * Double($0) / Double(n - 1) - 1; return Float(1 - t * t) } }
        let shaped = [Float](capacity: n + 16) { out in let s = x.span, w = window.span; for i in 0..<n { out.append(Float(s[i]) * w[i]) }; for _ in 0..<16 { out.append(0) } }
        var alike = InlineArray<13, Double>(repeating: 0)
        let d = shaped.span.bytes
        for k in 0...Self.most {
            var s = SIMD8<Double>.zero, i = 0
            while i < n { s += SIMD8<Double>(d.load(fromByteOffset: i &* 4, as: SIMD8<Float>.self)) * SIMD8<Double>(d.load(fromByteOffset: min(i &+ k, n &+ 8) &* 4, as: SIMD8<Float>.self)); i &+= 8 }
            alike[k] = s.sum()
        }
        guard alike[0] > 0 else { return Guess(order: -1) }
        // Each order follows from the one before (Levinson and Durbin).
        var a = InlineArray<12, Double>(repeating: 0), error = alike[0] * (1 + 1e-9), best = a, order = 0, least = Double.infinity
        for m in 0..<Self.most {
            var r = alike[m + 1]
            for k in 0..<m { r -= a[k] * alike[m - k] }
            let k = r / error, old = a
            a[m] = k
            for j in 0..<m { a[j] = old[j] - k * old[m - 1 - j] }
            error *= 1 - k * k
            if !(error > 0) { break }
            let bits = max(0.5 * Maths.log2(error / Double(n)), 0) * Double(n) + Double((m + 1) * (Self.precision + depth))
            if bits < least { least = bits; best = a; order = m + 1 }
        }
        guard order > 0 else { return Guess(order: -1) }
        var g = Guess(order: order, isFixed: false), largest = 0.0
        for k in 0..<order { largest = max(largest, best[k].magnitude) }
        g.shift = min(max(Self.precision - 2 - (largest > 0 ? Int(Maths.log2(largest).rounded(.down)) : 0), 0), 15)
        // What rounding takes from one is given to the next.
        var over = 0.0
        for k in 0..<order {
            let v = best[k] * Double(1 << g.shift) + over, w = min(max(v.rounded(), Double(-(1 << (Self.precision - 1)))), Double(1 << (Self.precision - 1) - 1))
            over = v - w; g.weights[k] = Int32(w)
        }
        return g
    }

    /// A number that stands for all samples, by which others can tell that nothing was lost (MD5, RFC 1321).
    static func sum(_ all: [Int32], _ bytes: Int) -> [UInt8] {
        let adds: InlineArray<64, UInt32> = InlineArray { UInt32((sineAndCosine(Double($0 + 1)).sine).magnitude * 4_294_967_296) }
        var state = SIMD4<UInt32>(0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476), block = InlineArray<16, UInt32>(repeating: 0), used = 0
        func mix(_ s: inout SIMD4<UInt32>, _ w: borrowing InlineArray<16, UInt32>) {
            var a = s[0], b = s[1], c = s[2], d = s[3]
            @inline(__always) func step(_ a: inout UInt32, _ b: UInt32, _ f: UInt32, _ i: Int, _ g: Int, _ t: UInt32) {
                let v = a &+ f &+ adds[i & 63] &+ w[g & 15]
                a = b &+ (v &<< t | v &>> (32 &- t))
            }
            // Four steps at a time, after which each number is in its place again.
            var i = 0
            while i < 16 {
                step(&a, b, d ^ b & (c ^ d), i, i, 7); step(&d, a, c ^ a & (b ^ c), i &+ 1, i &+ 1, 12)
                step(&c, d, b ^ d & (a ^ b), i &+ 2, i &+ 2, 17); step(&b, c, a ^ c & (d ^ a), i &+ 3, i &+ 3, 22); i &+= 4
            }
            while i < 32 {
                let g = 5 &* i &+ 1
                step(&a, b, (d & b) &+ (~d & c), i, g, 5); step(&d, a, (c & a) &+ (~c & b), i &+ 1, g &+ 5, 9)
                step(&c, d, (b & d) &+ (~b & a), i &+ 2, g &+ 10, 14); step(&b, c, (a & c) &+ (~a & d), i &+ 3, g &+ 15, 20); i &+= 4
            }
            while i < 48 {
                let g = 3 &* i &+ 5
                step(&a, b, b ^ c ^ d, i, g, 4); step(&d, a, a ^ b ^ c, i &+ 1, g &+ 3, 11)
                step(&c, d, d ^ a ^ b, i &+ 2, g &+ 6, 16); step(&b, c, c ^ d ^ a, i &+ 3, g &+ 9, 23); i &+= 4
            }
            while i < 64 {
                let g = 7 &* i
                step(&a, b, c ^ (b | ~d), i, g, 6); step(&d, a, b ^ (a | ~c), i &+ 1, g &+ 7, 10)
                step(&c, d, a ^ (d | ~b), i &+ 2, g &+ 14, 15); step(&b, c, d ^ (c | ~a), i &+ 3, g &+ 21, 21); i &+= 4
            }
            s = s &+ SIMD4(a, b, c, d)
        }
        func put(_ v: UInt32) { block[used >> 2] |= (v & 255) &<< UInt32((used & 3) * 8); used += 1; if used == 64 { mix(&state, block); block = InlineArray(repeating: 0); used = 0 } }
        let s = all.span
        var i = 0
        // Most of it is whole blocks of 16 bits.
        if bytes == 2 {
            while i &+ 32 <= s.count {
                for k in 0..<16 { block[k] = UInt32(truncatingIfNeeded: s[i &+ 2 &* k]) & 0xFFFF | UInt32(truncatingIfNeeded: s[i &+ 2 &* k &+ 1]) &<< 16 }
                mix(&state, block); i &+= 32
            }
            block = InlineArray(repeating: 0)
        }
        while i < s.count { let v = UInt32(bitPattern: s[i]); for k in 0..<bytes { put(v &>> UInt32(8 * k)) }; i += 1 }
        let length = UInt64(all.count * bytes * 8)
        put(0x80)
        while used != 56 { put(0) }
        for k in 0..<8 { put(UInt32(truncatingIfNeeded: length >> UInt64(8 * k))) }
        return (0..<16).map { UInt8(truncatingIfNeeded: state[$0 >> 2] >> UInt32(8 * ($0 & 3))) }
    }
}
