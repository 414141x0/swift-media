// Film/Reading.swift
// How films are read: bit by bit, or as a range that gets smaller with each thing that is known.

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
struct Arithmetic {
    let data: [UInt8]
    private var next = 0, range: UInt64 = 510, value: UInt64 = 0, spare = 0
    /// How likely each thing is, above what is more likely.
    var states = InlineArray<512, UInt8>(repeating: 0)
    /// How much of the range the less likely has, for each state and four ranges, and the state after what was found.
    private let parts: InlineArray<256, UInt8>, after: InlineArray<256, UInt8>

    init(_ data: [UInt8]) {
        self.data = data
        parts = InlineArray { ArithmeticTables.ranges[$0] }
        after = InlineArray { i in
            let p = i >> 1 & 63, m = i & 1
            return i < 128 ? UInt8(min(p + 1, p == 63 ? 63 : 62) << 1 | m) : UInt8(Int(ArithmeticTables.less[p]) << 1 | (p == 0 ? 1 - m : m))
        }
    }
    /// Begins at a byte. What was learned stays.
    mutating func start(at byte: Int) { next = byte; range = 510; value = 0; spare = -9; fill() }
    /// The first byte that wasn't used, after something has ended.
    var byte: Int { (next &* 8 &- spare &+ 7) &>> 3 }
    var isShort: Bool { next &- spare / 8 > data.count &+ 8 }

    @inline(__always) private mutating func fill() {
        let d = data.span.bytes
        var v: UInt32 = 0
        if next &+ 4 <= d.byteCount { v = d.load(fromByteOffset: next, as: UInt32.self, .bigEndian) } else { for k in 0..<4 { v = v &<< 8 | (next &+ k < d.byteCount ? UInt32(d.load(fromByteOffset: next &+ k, as: UInt8.self)) : 0) } }
        value = value &<< 32 | UInt64(v)
        next &+= 4; spare &+= 32
    }
    /// 1 or 0 for a thing.
    @inline(__always) mutating func bit(_ i: Int) -> Int {
        if spare < 8 { fill() }
        let s = states[i & 511], l = UInt64(parts[Int(s & 126) &<< 1 | Int(truncatingIfNeeded: range &>> 6) & 3]), r = range &- l, edge = r &<< UInt64(spare)
        // What is found can't be guessed, so nothing depends on it but numbers.
        let isLess: UInt64 = value >= edge ? 1 : 0, mask = 0 &- isLess
        value = value &- edge & mask
        let found = r ^ (r ^ l) & mask, shift = found.leadingZeroBitCount &- 55
        states[i & 511] = after[Int(s) | Int(truncatingIfNeeded: isLess) &<< 7]
        range = found &<< UInt64(shift); spare &-= shift
        return Int(s & 1) ^ Int(truncatingIfNeeded: isLess)
    }
    /// 1 or 0 where both are as likely.
    @inline(__always) mutating func even() -> Int {
        if spare < 8 { fill() }
        spare &-= 1
        let edge = range &<< UInt64(spare)
        if value >= edge { value &-= edge; return 1 }
        return 0
    }
    @inline(__always) mutating func even(_ n: Int) -> Int { var v = 0; for _ in 0..<n { v = v &<< 1 | even() }; return v }
    /// Whether something ends here.
    mutating func isEnd() -> Bool {
        if spare < 8 { fill() }
        range &-= 2
        // The end takes seven bits more, of which the last is always 1.
        if value >= range &<< UInt64(spare) { spare &-= 7; return true }
        let shift = range < 256 ? 1 : 0
        range = range &<< UInt64(shift); spare &-= shift
        return false
    }
}
