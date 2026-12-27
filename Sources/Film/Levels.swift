// Film/Levels.swift
// How pixels become the numbers that are written: what is left after a guess, as frequencies, in steps that aren't finer than they have to be.

import SIMDKit

extension Blocks {
    /// Four rows, each with four blocks of 4 by 4 side by side.
    typealias Four = InlineArray<4, W>

    /// Every other one of 64 numbers, twice. Seen as places of six bits, the lowest two become the highest.
    @inline(__always) private static func rolled(_ v: Four) -> Four {
        @inline(__always) func once(_ v: Four) -> Four {
            [W(lowHalf: v[0].evenHalf, highHalf: v[1].evenHalf), W(lowHalf: v[2].evenHalf, highHalf: v[3].evenHalf), W(lowHalf: v[0].oddHalf, highHalf: v[1].oddHalf), W(lowHalf: v[2].oddHalf, highHalf: v[3].oddHalf)]
        }
        return once(once(v))
    }
    @inline(__always) private static func forward(_ v: Four) -> Four {
        let a = v[0] &+ v[3], b = v[1] &+ v[2], c = v[0] &- v[3], d = v[1] &- v[2]
        return [a &+ b, c &+ c &+ d, a &- b, c &- d &- d]
    }
    /// The frequencies of four blocks, one after the other, each in the order in which they are written.
    @inline(__always) static func frequencies(_ rows: Four) -> Four {
        // Rows, blocks and columns become columns, rows and blocks, then blocks, columns and rows.
        let v = rolled(forward(rolled(forward(rows))))
        @inline(__always) func inOrder(_ w: W) -> W {
            let b = SIMD32<UInt8>(lowHalf: w.lowHalf.bytes, highHalf: w.highHalf.bytes)
            return W(lowHalf: SIMD8(bytes: b.lanes(at: SIMD16(0, 1, 8, 9, 2, 3, 4, 5, 10, 11, 16, 17, 24, 25, 18, 19))),
                     highHalf: SIMD8(bytes: b.lanes(at: SIMD16(12, 13, 6, 7, 14, 15, 20, 21, 26, 27, 28, 29, 22, 23, 30, 31))))
        }
        return [inOrder(v[0]), inOrder(v[1]), inOrder(v[2]), inOrder(v[3])]
    }

    /// How much is left to be written after a guess: the sum of all frequencies of a simple kind, for `h` rows.
    /// - Parameter mask: Which columns count.
    @inline(__always) static func effort(_ a: borrowing Rows, _ b: borrowing Rows, _ h: Int, _ mask: B) -> Int {
        var sum = SIMD8<UInt32>.zero, y = 0
        @inline(__always) func across(_ r: Int) -> W {
            let v = wide(a[r & 15] & mask) &- wide(b[r & 15] & mask), w = W(lowHalf: v.evenHalf &+ v.oddHalf, highHalf: v.evenHalf &- v.oddHalf)
            return W(lowHalf: w.evenHalf &+ w.oddHalf, highHalf: w.evenHalf &- w.oddHalf)
        }
        @inline(__always) func add(_ v: W) { let m = v.lowHalf.magnitudes &+ v.highHalf.magnitudes; sum &+= SIMD8<UInt32>(truncatingIfNeeded: SIMD8<UInt16>(truncatingIfNeeded: m)) }
        while y < h {
            let p = across(y), q = across(y &+ 1), r = across(y &+ 2), s = across(y &+ 3), a = p &+ q, b = p &- q, c = r &+ s, d = r &- s
            add(a &+ c); add(a &- c); add(b &+ d); add(b &- d)
            y &+= 4
        }
        return Int(sum.wrappedSum()) &>> 1
    }
    /// The same with frequencies of 8 by 8 pixels. What is less here is better written that way.
    @inline(__always) static func effort8(_ a: borrowing Rows, _ b: borrowing Rows, _ h: Int, _ mask: B) -> Int {
        var sum = SIMD8<UInt32>.zero, y = 0
        while y < h {
            var s = InlineArray<8, W>(repeating: .zero)
            for r in 0..<8 {
                var v = wide(a[(y &+ r) & 15] & mask) &- wide(b[(y &+ r) & 15] & mask)
                for _ in 0..<3 { v = W(lowHalf: v.evenHalf &+ v.oddHalf, highHalf: v.evenHalf &- v.oddHalf) }
                s[r] = v
            }
            for step in [4, 2, 1] { for k in 0..<8 where k & step == 0 { let p = s[k], q = s[(k | step) & 7]; s[k] = p &+ q; s[(k | step) & 7] = p &- q } }
            for r in 0..<8 { sum &+= SIMD8<UInt32>(truncatingIfNeeded: SIMD8<UInt16>(truncatingIfNeeded: s[r].lowHalf.magnitudes)) &+ SIMD8<UInt32>(truncatingIfNeeded: SIMD8<UInt16>(truncatingIfNeeded: s[r].highHalf.magnitudes)) }
            y &+= 8
        }
        return Int(sum.wrappedSum()) &>> 2
    }
    /// The frequencies of 8 by 8 pixels, row by row.
    @inline(__always) static func frequencies8(_ s: inout Eight) {
        @inline(__always) func step(_ x: inout Eight) {
            let s0 = x[0] &+ x[7], s1 = x[1] &+ x[6], s2 = x[2] &+ x[5], s3 = x[3] &+ x[4], a0 = s0 &+ s3, a1 = s1 &+ s2, a2 = s0 &- s3, a3 = s1 &- s2
            let d0 = x[0] &- x[7], d1 = x[1] &- x[6], d2 = x[2] &- x[5], d3 = x[3] &- x[4]
            let a4 = d1 &+ d2 &+ d0 &+ (d0 &>> 1), a5 = d0 &- d3 &- d2 &- (d2 &>> 1), a6 = d0 &+ d3 &- d1 &- (d1 &>> 1), a7 = d1 &- d2 &+ d3 &+ (d3 &>> 1)
            x[0] = a0 &+ a1; x[1] = a4 &+ (a7 &>> 2); x[2] = a2 &+ (a3 &>> 1); x[3] = a5 &+ (a6 &>> 2)
            x[4] = a0 &- a1; x[5] = a6 &- (a5 &>> 2); x[6] = (a2 &>> 1) &- a3; x[7] = (a4 &>> 2) &- a7
        }
        step(&s); turn8(&s); step(&s); turn8(&s)
    }
    /// The same for 4 by 4 pixels, all of them in one.
    @inline(__always) static func effort(_ a: B, _ b: B) -> Int {
        var v = wide(a) &- wide(b)
        for _ in 0..<4 { v = W(lowHalf: v.evenHalf &+ v.oddHalf, highHalf: v.evenHalf &- v.oddHalf) }
        return Int((v.lowHalf.magnitudes &+ v.highHalf.magnitudes).sum()) &>> 1
    }
    /// A bit for each number that isn't 0.
    @inline(__always) static func places(_ v: W) -> UInt16 { (narrow(W(lowHalf: v.lowHalf.magnitudes, highHalf: v.highHalf.magnitudes)) .!= B.zero).bits }
}

/// Makes numbers smaller, all of them by the same step. What is less than most of a step becomes nothing, as it costs more than it shows.
struct Steps {
    typealias W = Blocks.W
    private let factors: SIMD16<UInt16>, shift: UInt32, half: UInt32
    /// Those for 8 by 8, of which every fourth row is the same.
    private let factors8: InlineArray<4, SIMD8<UInt16>>
    /// The scale that this is for, from 0 for the finest to 51.
    let scale: Int

    init(_ scale: Int, isIntra: Bool) {
        let all: InlineArray<6, SIMD3<UInt16>> = [SIMD3(13107, 8066, 5243), SIMD3(11916, 7490, 4660), SIMD3(10082, 6554, 4194), SIMD3(9362, 5825, 3647), SIMD3(8192, 5243, 3355), SIMD3(7282, 4559, 2893)]
        let f = all[scale % 6], a = f[0], b = f[1], c = f[2]
        self.scale = scale
        factors = SIMD16(a, b, b, a, c, a, b, b, b, b, c, a, c, b, b, c)
        let eight: InlineArray<6, InlineArray<6, UInt16>> = [[13107, 11428, 20972, 12222, 16777, 15481], [11916, 10826, 19174, 11058, 14980, 14290], [10082, 8943, 15978, 9675, 12710, 11985],
                                                             [9362, 8228, 14913, 8931, 11984, 11259], [8192, 7346, 13159, 7740, 10486, 9777], [7282, 6428, 11570, 6830, 9118, 8640]]
        let e = eight[scale % 6], odd = SIMD8(e[3], e[1], e[5], e[1], e[3], e[1], e[5], e[1])
        factors8 = [SIMD8(e[0], e[3], e[4], e[3], e[0], e[3], e[4], e[3]), odd, SIMD8(e[4], e[5], e[2], e[5], e[4], e[5], e[2], e[5]), odd]
        shift = UInt32(15 + scale / 6); half = (1 &<< shift) / (isIntra ? 3 : 6)
    }
    @inline(__always) func callAsFunction(_ v: W) -> W { W(lowHalf: Self.some(v.lowHalf, factors.lowHalf, half, shift), highHalf: Self.some(v.highHalf, factors.highHalf, half, shift)) }
    /// The same for a row of 8 by 8.
    @inline(__always) func row(_ r: Int, _ v: SIMD8<Int16>) -> SIMD8<Int16> { Self.some(v, factors8[r & 3], half &* 2, shift &+ 1) }
    @inline(__always) private static func some(_ v: SIMD8<Int16>, _ f: SIMD8<UInt16>, _ half: UInt32, _ shift: UInt32) -> SIMD8<Int16> {
        let s = v &>> 15, m = SIMD8<UInt16>(truncatingIfNeeded: v.magnitudes), l = (m.products(f) &+ half) &>> shift
        return (SIMD8<Int16>(truncatingIfNeeded: SIMD8<UInt16>(clamping: l)) ^ s) &- s
    }
    /// The same for means that were made into frequencies once more, and are twice as large.
    @inline(__always) func mean(_ v: Int) -> Int16 {
        let l = Int16(truncatingIfNeeded: (abs(v) &* Int(factors[0]) &+ 2 &* Int(half)) &>> Int(shift &+ 1))
        return v < 0 ? 0 &- l : l
    }
}
