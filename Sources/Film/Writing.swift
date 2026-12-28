// Film/Writing.swift
// The opposite of `Reading.swift`: how films are written.

import MediaBits

/// Writes things of which one of two is more likely than the other, as `Arithmetic` reads them.
struct ArithmeticWriter {
    private(set) var bytes: [UInt8] = []
    /// How likely each thing is, above what is more likely.
    private var states: InlineArray<2048, UInt8>
    private var low: UInt64 = 0, range: UInt64 = 510, count = -9
    /// Bytes of 255, which become 0 if something is still carried over.
    private var waiting = 0
    private let parts: InlineArray<256, UInt8>, after: InlineArray<256, UInt8>

    /// Begins where a reader would, with what that knows.
    init(_ a: borrowing Arithmetic<2048>) { states = a.states; parts = a.parts; after = a.after }

    @inline(__always) mutating func bit(_ i: Int, _ v: Int) {
        let s = states[i & 2047], less = UInt64(parts[Int(s & 126) &<< 1 | Int(truncatingIfNeeded: range &>> 6) & 3])
        range &-= less
        let isLess = Int(s & 1) ^ v
        if isLess != 0 { low &+= range; range = less }
        states[i & 2047] = after[Int(s) | isLess &<< 7]
        let shift = range.leadingZeroBitCount &- 55
        range = range &<< UInt64(shift); low = low &<< UInt64(shift); count &+= shift
        if count >= 0 { put() }
    }
    /// 1 or 0 where both are as likely.
    @inline(__always) mutating func even(_ v: Int) {
        low = low &<< 1 &+ (v != 0 ? range : 0); count &+= 1
        if count >= 0 { put() }
    }
    mutating func even(_ v: Int, _ n: Int) { for k in stride(from: n - 1, through: 0, by: -1) { even(v >> k & 1) } }
    /// Says whether everything ends here. If so, nothing may follow.
    mutating func end(_ isEnd: Bool) {
        range &-= 2
        if !isEnd {
            if range < 256 { range = range &<< 1; low = low &<< 1; count &+= 1; if count >= 0 { put() } }
            return
        }
        // The last bit that is written is the one that ends a unit.
        low = ((low &+ range) &<< 7 | 0x80) & ~0x7F; low = low &<< 3; count &+= 10
        while count >= 0 { put() }
        if count > -8 { low = low &<< UInt64(-count); count = 0; put() }
        while waiting > 0 { bytes.append(255); waiting -= 1 }
    }
    private mutating func put() {
        let out = low &>> UInt64(count &+ 10)
        low &= 1 &<< UInt64(count &+ 10) &- 1; count &-= 8
        let carry = UInt8(truncatingIfNeeded: out &>> 8), isFull = out & 255 == 255
        if isFull, carry == 0 { waiting &+= 1; return }
        if carry != 0, let last = bytes.indices.last { bytes[last] &+= 1 }
        while waiting > 0 { bytes.append(carry &- 1); waiting &-= 1 }
        if isFull { waiting = 1 } else { bytes.append(UInt8(truncatingIfNeeded: out)) }
    }

    /// Numbers of which most are 0, as `Arithmetic.numbers` reads them.
    /// - Parameters:
    ///   - n: How many there can be, and `mask` a bit for each that isn't 0. One at least isn't.
    ///   - at: What says whether a number isn't 0, whether it is the last one, and how large it is.
    @inline(__always) mutating func numbers(_ n: Int, _ mask: UInt64, at place: Int, _ last: Int, _ size: Int, most: Int, _ level: (Int) -> Int, _ shared: (Int) -> (Int, Int)) {
        let end = 63 &- mask.leadingZeroBitCount
        var i = 0
        while i <= end, i < n &- 1 {
            let (a, b) = shared(i), isThere = Int(truncatingIfNeeded: mask &>> UInt64(i)) & 1
            bit(place &+ a, isThere)
            if isThere != 0 { bit(last &+ b, i == end ? 1 : 0) }
            i &+= 1
        }
        var ones = 1, more = 0, rest = mask
        while rest != 0 {
            let i = 63 &- rest.leadingZeroBitCount, c = level(i), m = abs(c)
            rest ^= 1 &<< UInt64(i)
            bit(size &+ ones, m > 1 ? 1 : 0)
            if m > 1 {
                let s = size &+ 5 &+ min(most, more)
                for _ in 0..<min(m &- 2, 13) { bit(s, 1) }
                if m < 15 { bit(s, 0) } else { long(m &- 15, 0) }
                more &+= 1; ones = 0
            } else if ones > 0, ones < 4 { ones &+= 1 }
            even(c < 0 ? 1 : 0)
        }
    }
    /// The rest of a large number: how many bits it has, and those.
    mutating func long(_ v: Int, _ bits: Int) {
        var rest = v, e = bits
        while rest >= 1 &<< e { even(1); rest &-= 1 &<< e; e &+= 1 }
        even(0); even(rest, e)
    }
}

extension Unit {
    /// Puts a head and a byte wherever something would look like the start of another unit.
    static func bytes(head: UInt8, _ d: [UInt8]) -> [UInt8] {
        [UInt8](capacity: d.count * 3 / 2 + 2) { out in
            out.append(head)
            var zeros = 0
            for b in d {
                if zeros == 2, b < 4 { out.append(3); zeros = 0 }
                out.append(b)
                zeros = b == 0 ? zeros &+ 1 : 0
            }
        }
    }
}
