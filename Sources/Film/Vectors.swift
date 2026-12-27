// Film/Vectors.swift
// Numbers made wider and narrower. Written out lane by lane, each of these is one instruction or two, and is never a call.

import SIMDKit

extension SIMD8<Int16> {
    @inline(__always) init(_ v: SIMD8<UInt8>) { self = SIMD8<Int16>(Int16(v[0]), Int16(v[1]), Int16(v[2]), Int16(v[3]), Int16(v[4]), Int16(v[5]), Int16(v[6]), Int16(v[7])) }
    /// The lower half of each.
    @inline(__always) init(low v: SIMD8<Int32>) { self = SIMD8<Int16>(Int16(truncatingIfNeeded: v[0]), Int16(truncatingIfNeeded: v[1]), Int16(truncatingIfNeeded: v[2]), Int16(truncatingIfNeeded: v[3]), Int16(truncatingIfNeeded: v[4]), Int16(truncatingIfNeeded: v[5]), Int16(truncatingIfNeeded: v[6]), Int16(truncatingIfNeeded: v[7])) }
}
extension SIMD8<Int32> {
    /// Not less than 0 and not more than another number.
    @inline(__always) func limited(_ high: Int32) -> SIMD8<Int32> { greater(.zero).lesser(SIMD8(repeating: high)) }
    @inline(__always) init(_ v: SIMD8<Int16>) { self = SIMD8<Int32>(Int32(v[0]), Int32(v[1]), Int32(v[2]), Int32(v[3]), Int32(v[4]), Int32(v[5]), Int32(v[6]), Int32(v[7])) }
}
extension SIMD8<UInt8> {
    /// The lower half of each.
    @inline(__always) init(low v: SIMD8<Int16>) { self = SIMD8<UInt8>(UInt8(truncatingIfNeeded: v[0]), UInt8(truncatingIfNeeded: v[1]), UInt8(truncatingIfNeeded: v[2]), UInt8(truncatingIfNeeded: v[3]), UInt8(truncatingIfNeeded: v[4]), UInt8(truncatingIfNeeded: v[5]), UInt8(truncatingIfNeeded: v[6]), UInt8(truncatingIfNeeded: v[7])) }
}
extension SIMD8<Int16> {
    /// Not less and not more than some numbers.
    @inline(__always) func limited(_ low: Int16, _ high: Int16) -> SIMD8<Int16> { greater(SIMD8(repeating: low)).lesser(SIMD8(repeating: high)) }
    /// Not less than 0 and not more than 255. The signs make the masks, which is faster than comparing.
    @inline(__always) var limited: SIMD8<Int16> { limited(0, 255) }
    /// Not less than -128 and not more than 127.
    @inline(__always) var limitedSigned: SIMD8<Int16> { limited(-128, 127) }
    /// How far from zero.
    @inline(__always) var size: SIMD8<Int16> { magnitudes }
}
extension InlineArray where count == 8, Element == SIMD8<Int16> {
    /// Rows become columns, with three rounds of shuffling cards.
    @inline(__always) mutating func transpose() {
        @inline(__always) func pairs(_ a: Element, _ b: Element) -> (Element, Element) {
            (Element(a[0], b[0], a[1], b[1], a[2], b[2], a[3], b[3]), Element(a[4], b[4], a[5], b[5], a[6], b[6], a[7], b[7]))
        }
        for _ in 0..<3 {
            let (a, b) = pairs(self[0], self[4]), (c, d) = pairs(self[1], self[5]), (e, f) = pairs(self[2], self[6]), (g, h) = pairs(self[3], self[7])
            self[0] = a; self[1] = b; self[2] = c; self[3] = d; self[4] = e; self[5] = f; self[6] = g; self[7] = h
        }
    }
}
extension SIMD16<Int16> {
    /// Eight numbers from a place on that is less than eight and known where this is used. One load and seven of these are checked once, eight loads eight times.
    @inline(__always) func eight(from n: Int) -> SIMD8<Int16> {
        switch n {
        case 0: lowHalf
        case 1: SIMD8(self[1], self[2], self[3], self[4], self[5], self[6], self[7], self[8])
        case 2: SIMD8(self[2], self[3], self[4], self[5], self[6], self[7], self[8], self[9])
        case 3: SIMD8(self[3], self[4], self[5], self[6], self[7], self[8], self[9], self[10])
        case 4: SIMD8(self[4], self[5], self[6], self[7], self[8], self[9], self[10], self[11])
        case 5: SIMD8(self[5], self[6], self[7], self[8], self[9], self[10], self[11], self[12])
        case 6: SIMD8(self[6], self[7], self[8], self[9], self[10], self[11], self[12], self[13])
        default: SIMD8(self[7], self[8], self[9], self[10], self[11], self[12], self[13], self[14])
        }
    }
}
