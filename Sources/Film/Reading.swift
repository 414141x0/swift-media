// Film/Reading.swift
// How films are read: bit by bit, or as a range that gets smaller with each thing that is known.

import SIMDKit
import MediaBits

/// Bits that belong to whoever reads them. Behind their end there are only zeros.
struct FilmBits {
    let data: [UInt8]
    var position: Int
    init(_ data: [UInt8], at position: Int = 0) { self.data = data; self.position = position }

    var isShort: Bool { position > data.count &* 8 }
    /// At least 57 bits, from the highest one on.
    @inline(__always) var ahead: UInt64 {
        let i = position &>> 3, d = data.span.bytes
        return (i &+ 8 <= d.byteCount ? d.load(fromByteOffset: i, as: UInt64.self, .bigEndian) : last(i)) &<< UInt64(position & 7)
    }
    private func last(_ i: Int) -> UInt64 { var v: UInt64 = 0; for k in 0..<8 { v = v &<< 8 | (i &+ k < data.count ? UInt64(data[i &+ k]) : 0) }; return v }
    /// The next `n` bits, 32 at the most.
    @inline(__always) mutating func take(_ n: Int) -> Int { let v = Int(truncatingIfNeeded: (ahead &>> 1) &>> UInt64(63 &- n)); position &+= n; return v }
    @inline(__always) mutating func flag() -> Bool { take(1) != 0 }
    mutating func skip(_ n: Int) { position &+= n }
    mutating func align() { position = (position + 7) & ~7 }
    /// A number that is short if it is small: as many zeros as it has bits after its first.
    @inline(__always) mutating func number() -> Int {
        let a = ahead, z = a.leadingZeroBitCount
        if z > 24 { return longNumber() }
        position &+= 2 &* z &+ 1
        return Int(truncatingIfNeeded: a &>> UInt64(63 &- 2 &* z)) &- 1
    }
    private mutating func longNumber() -> Int { let z = ahead.leadingZeroBitCount; if z > 32 { position = data.count * 8 + 1; return 0 }; skip(z + 1); return (1 << z) - 1 + take(z) }
    /// The same with a sign: 0, 1, -1, 2, -2 and so on.
    @inline(__always) mutating func signedNumber() -> Int { let v = number(); return v & 1 == 1 ? (v &+ 1) &>> 1 : 0 &- (v &>> 1) }
    /// Whether anything comes before the bit that ends all.
    var hasMore: Bool {
        var end = data.count
        while end > 0, data[end - 1] == 0 { end -= 1 }
        return end > 0 && position < end * 8 - 1 - data[end - 1].trailingZeroBitCount
    }
}

/// What a film is sent in: a kind and its content, without the bytes that keep it from looking like the start of another.
struct Unit {
    let head: Int, data: [UInt8]

    /// - Parameter skip: How many bytes the head has.
    init(_ d: RawSpan, skip: Int) {
        head = skip == 1 ? Int(d.load(fromByteOffset: 0, as: UInt8.self)) : Int(d.load(fromByteOffset: 0, as: UInt16.self, .bigEndian))
        data = [UInt8](capacity: d.byteCount) { out in
            var i = skip, zeros = 0
            let n = d.byteCount
            while i < n {
                // Nothing has to be left out where no byte is 0.
                while zeros == 0, i &+ 16 <= n {
                    let v = d.load(fromByteOffset: i, as: SIMD16<UInt8>.self)
                    if v.min() == 0 { break }
                    for k in 0..<16 { out.append(v[k]) }
                    i &+= 16
                }
                if i >= n { break }
                let b = d.load(fromByteOffset: i, as: UInt8.self)
                i &+= 1
                if zeros >= 2, b == 3 { zeros = 0; continue }
                zeros = b == 0 ? zeros &+ 1 : 0
                out.append(b)
            }
        }
    }
    /// Cuts data into units: after each length of `size` bytes, or, if that is 0, where three bytes say that one begins.
    static func ranges(_ d: RawSpan, size: Int) -> [Range<Int>] {
        var all: [Range<Int>] = [], i = 0
        if size > 0 {
            while i + size <= d.byteCount {
                var n = 0
                for k in 0..<size { n = n << 8 | Int(d.load(fromByteOffset: i + k, as: UInt8.self)) }
                i += size
                if n > d.byteCount - i { n = d.byteCount - i }
                if n > 0 { all.append(i..<i + n) }
                i += n
            }
            return all
        }
        var start = -1
        while i + 3 <= d.byteCount {
            if d.load(fromByteOffset: i + 2, as: UInt8.self) > 1 { i += 3; continue }
            if d.load(fromByteOffset: i, as: UInt16.self) == 0, d.load(fromByteOffset: i + 2, as: UInt8.self) == 1 {
                if start >= 0 { all.append(start..<trimmed(d, start, i)) }
                start = i + 3; i += 3
            } else { i += 1 }
        }
        if start >= 0 { all.append(start..<trimmed(d, start, d.byteCount)) }
        return all.filter { !$0.isEmpty }
    }
    private static func trimmed(_ d: RawSpan, _ start: Int, _ end: Int) -> Int { var e = end; while e > start, d.load(fromByteOffset: e - 1, as: UInt8.self) == 0 { e -= 1 }; return e }
}

/// Reads things of which one of two is more likely than the other. How likely, each kind of thing learns on the way.
/// - Parameter things: How many there are, a power of two.
struct Arithmetic<let things: Int> {
    /// Where it is, and how far the range has come. Whoever reads a lot takes this in hand.
    struct Place { var next = 0, range: UInt64 = 510, value: UInt64 = 0, spare = 0 }
    let data: [UInt8]
    var place = Place()
    /// How likely each thing is, above what is more likely.
    var states = InlineArray<things, UInt8>(repeating: 0)
    /// How much of the range the less likely has, for each state and four ranges, and the state after what was found.
    let parts: InlineArray<256, UInt8>, after: InlineArray<256, UInt8>

    init(_ data: [UInt8]) {
        self.data = data
        parts = InlineArray { ArithmeticTables.ranges[$0] }
        after = InlineArray { i in
            let p = i >> 1 & 63, m = i & 1
            return i < 128 ? UInt8(min(p + 1, p == 63 ? 63 : 62) << 1 | m) : UInt8(Int(ArithmeticTables.less[p]) << 1 | (p == 0 ? 1 - m : m))
        }
    }
    /// Begins at a byte. What was learned stays.
    mutating func start(at byte: Int) { var p = Place(next: byte, spare: -9); Self.fill(&p, data.span.bytes); place = p }
    /// The first byte that wasn't used, after something has ended.
    var byte: Int { (place.next &* 8 &- place.spare &+ 7) &>> 3 }
    var isShort: Bool { place.next &- place.spare / 8 > data.count &+ 8 }

    @inline(__always) static func fill(_ p: inout Place, _ d: borrowing RawSpan) {
        let v = p.next &+ 4 <= d.byteCount ? d.load(fromByteOffset: p.next, as: UInt32.self, .bigEndian) : end(p.next, d)
        p.value = p.value &<< 32 | UInt64(v)
        p.next &+= 4; p.spare &+= 32
    }
    @inline(never) private static func end(_ i: Int, _ d: borrowing RawSpan) -> UInt32 { var v: UInt32 = 0; for k in 0..<4 { v = v &<< 8 | (i &+ k < d.byteCount ? UInt32(d.load(fromByteOffset: i &+ k, as: UInt8.self)) : 0) }; return v }
    /// 1 or 0 for a thing.
    @inline(__always) mutating func bit(_ i: Int, _ p: inout Place, _ d: borrowing RawSpan) -> Int {
        if p.spare < 8 { Self.fill(&p, d) }
        let s = states[i & (things &- 1)], l = UInt64(parts[Int(s & 126) &<< 1 | Int(truncatingIfNeeded: p.range &>> 6) & 3]), r = p.range &- l, edge = r &<< UInt64(p.spare)
        // What is found can't be guessed, so nothing depends on it but numbers.
        let isLess: UInt64 = p.value >= edge ? 1 : 0, mask = 0 &- isLess
        p.value = p.value &- edge & mask
        let found = r ^ (r ^ l) & mask, shift = found.leadingZeroBitCount &- 55
        states[i & (things &- 1)] = after[Int(s) | Int(truncatingIfNeeded: isLess) &<< 7]
        p.range = found &<< UInt64(shift); p.spare &-= shift
        return Int(s & 1) ^ Int(truncatingIfNeeded: isLess)
    }
    /// 1 or 0 where both are as likely.
    @inline(__always) static func even(_ p: inout Place, _ d: borrowing RawSpan) -> Int {
        if p.spare < 8 { fill(&p, d) }
        p.spare &-= 1
        let edge = p.range &<< UInt64(p.spare), isAbove: UInt64 = p.value >= edge ? 1 : 0
        p.value = p.value &- edge & (0 &- isAbove)
        return Int(truncatingIfNeeded: isAbove)
    }
    /// Up to 16 of those. Each says whether half of what is left is reached, so together they are a quotient,
    /// which is only larger than it can be if data are damaged.
    @inline(__always) static func even(_ n: Int, _ p: inout Place, _ d: borrowing RawSpan) -> Int {
        if p.spare < 17 { fill(&p, d) }
        p.spare &-= n
        let part = p.range &<< UInt64(p.spare), v = min(p.value / part, 1 &<< UInt64(n) &- 1)
        p.value &-= v &* part
        return Int(truncatingIfNeeded: v)
    }
    mutating func bit(_ i: Int) -> Int { let data = data; var p = place; let v = bit(i, &p, data.span.bytes); place = p; return v }
    mutating func even() -> Int { var p = place; let v = Self.even(&p, data.span.bytes); place = p; return v }
    @inline(__always) mutating func even(_ n: Int) -> Int { var v = 0, n = n, p = place; while n > 16 { v = v &<< 16 | Self.even(16, &p, data.span.bytes); n &-= 16 }; v = v &<< n | Self.even(n, &p, data.span.bytes); place = p; return v }
    /// Whether something ends here.
    mutating func isEnd() -> Bool {
        var p = place
        if p.spare < 8 { Self.fill(&p, data.span.bytes) }
        p.range &-= 2
        let isEnd = p.value >= p.range &<< UInt64(p.spare)
        if !isEnd, p.range < 256 { p.range = p.range &<< 1; p.spare &-= 1 }
        place = p
        return isEnd
    }

    /// Numbers of which most are 0: which of the first `n` aren't, and what they are. Returns how many.
    /// - Parameters:
    ///   - at: What says whether a number isn't 0, whether it is the last one, and how large it is.
    ///   - most: How many things there are for numbers that are larger than 2, without the first.
    @inline(__always) mutating func numbers(_ n: Int, at place0: Int, _ last: Int, _ size: Int, most: Int, _ found: inout InlineArray<64, UInt8>, _ values: inout InlineArray<64, Int32>, _ shared: (Int) -> (Int, Int)) -> Int {
        let data = data, d = data.span.bytes
        var p = place, k = 0, i = 0
        while i < n &- 1 {
            let (a, b) = shared(i)
            if bit(place0 &+ a, &p, d) == 1 { found[k & 63] = UInt8(truncatingIfNeeded: i); k &+= 1; if bit(last &+ b, &p, d) == 1 { break } }
            i &+= 1
        }
        if i == n &- 1 { found[k & 63] = UInt8(truncatingIfNeeded: i); k &+= 1 }
        var ones = 1, more = 0, c = k &- 1
        while c >= 0 {
            var v: Int32 = 1
            if bit(size &+ ones, &p, d) == 1 {
                let s = size &+ 5 &+ min(most, more)
                v = 2
                while v < 15, bit(s, &p, d) == 1 { v &+= 1 }
                if v == 15 {
                    var e = 0
                    while e < 24, Self.even(&p, d) == 1 { v &+= 1 &<< Int32(e); e &+= 1 }
                    while e > 0 { e &-= 1; v &+= Int32(truncatingIfNeeded: Self.even(&p, d)) &<< Int32(e) }
                }
                more &+= 1; ones = 0
            } else if ones > 0, ones < 4 { ones &+= 1 }
            let sign = Int32(truncatingIfNeeded: 0 &- Self.even(&p, d))
            values[c & 63] = (v ^ sign) &- sign
            c &-= 1
        }
        place = p
        return k
    }
}
