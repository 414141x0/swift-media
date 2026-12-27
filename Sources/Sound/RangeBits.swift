// Sound/RangeBits.swift
// Bits as Opus packs them: numbers that share a range from the front, and plain bits from the back.

/// Reads both ends of a packet. Behind them there are only zeros.
struct RangeBits: ~Escapable {
    let bytes: RawSpan
    /// Where the packet ends for this reader.
    private(set) var end: Int
    private var next = 0, last: UInt32 = 0, range: UInt32 = 128, value: UInt32 = 0, part: UInt32 = 0
    /// How many bits are taken, those that are still in the range included.
    private var taken = 9
    /// How many plain bits are taken.
    private var plain = 0

    @_lifetime(copy bytes)
    init(_ bytes: RawSpan) {
        self.bytes = bytes; end = bytes.byteCount
        last = byte()
        value = 127 - last >> 1
        fill()
    }
    /// Leaves out bytes at the end, which are for something else.
    @_lifetime(self: copy self) mutating func drop(_ n: Int) { end = max(end - n, 0) }

    /// How many bits are used, rounded up.
    var used: Int { taken - (32 - range.leadingZeroBitCount) }
    /// The same in eighths of a bit.
    var usedEighths: Int {
        var l = 32 - range.leadingZeroBitCount, r = range >> UInt32(l - 16)
        for _ in 0..<3 { r = (r &* r) >> 15; let b = r >> 16; l = l << 1 | Int(b); r >>= b }
        return taken << 3 - l
    }
    /// Takes all that is left, so that nothing else is read.
    @_lifetime(self: copy self) mutating func finish() { taken += end * 8 - used }
    /// What the coder had at the same place, which serves as a number that nobody chose.
    var state: UInt32 { range }

    @_lifetime(self: copy self) @inline(__always) private mutating func byte() -> UInt32 {
        guard next < end else { return 0 }
        next &+= 1
        return UInt32(bytes.load(fromByteOffset: next &- 1, as: UInt8.self))
    }
    @_lifetime(self: copy self) @inline(__always) private mutating func fill() {
        while range <= 1 << 23 {
            let before = last
            last = byte()
            taken &+= 8; range &<<= 8
            value = (value &<< 8 &+ (255 & ~((before &<< 8 | last) &>> 1))) & 0x7FFF_FFFF
        }
    }

    /// The next symbol. For each one the table has what is left of 256, or of another power of 2, behind it.
    @_lifetime(self: copy self) mutating func symbol(_ table: [UInt8], _ from: Int = 0, bits: UInt32 = 8) -> Int {
        let r = range &>> bits
        var i = from, above = range, s = r &* UInt32(table[i])
        while value < s { above = s; i &+= 1; s = r &* UInt32(table[i]) }
        value &-= s; range = above &- s
        fill()
        return i &- from
    }
    /// Something that is true once in two to the power of `n`.
    @_lifetime(self: copy self) mutating func flag(_ n: UInt32) -> Bool {
        let s = range &>> n, isSet = value < s
        if isSet { range = s } else { value &-= s; range &-= s }
        fill()
        return isSet
    }
    /// Something that is true in `share` of 256 cases.
    @_lifetime(self: copy self) mutating func flag(share: UInt8) -> Bool {
        let s = (range &>> 8) &* UInt32(share), isSet = value < s
        if isSet { range = s } else { value &-= s; range &-= s }
        fill()
        return isSet
    }
    /// Looks where in `all` parts the next symbol is. After it, `take` has to say which of them are its own.
    @_lifetime(self: copy self) mutating func find(in all: Int) -> Int {
        part = range / UInt32(all)
        return all - min(Int(value / part) + 1, all)
    }
    @_lifetime(self: copy self) mutating func take(_ from: Int, _ to: Int, in all: Int) {
        let s = part &* UInt32(all - to)
        value &-= s
        range = from > 0 ? part &* UInt32(to - from) : range &- s
        fill()
    }
    /// A number below `n`, all as likely.
    @_lifetime(self: copy self) mutating func number(below n: Int) -> Int {
        let bits = Int.bitWidth - (n - 1).leadingZeroBitCount - 8
        guard bits > 0 else { let v = find(in: n); take(v, v + 1, in: n); return v }
        let high = (n - 1) >> bits + 1, v = find(in: high)
        take(v, v + 1, in: high)
        return min(v << bits | self.bits(bits), n - 1)
    }
    /// Plain bits, 25 at the most.
    @_lifetime(self: copy self) mutating func bits(_ n: Int) -> Int {
        let e = end &- plain &>> 3
        var v: UInt32 = 0
        if e >= 4 { v = bytes.load(fromByteOffset: e &- 4, as: UInt32.self, .bigEndian) } else { for k in 0..<4 where e - 1 - k >= 0 { v |= UInt32(bytes.load(fromByteOffset: e - 1 - k, as: UInt8.self)) << UInt32(8 * k) } }
        v = v &>> UInt32(plain & 7) & (1 &<< UInt32(n) &- 1)
        plain &+= n; taken &+= n
        return Int(v)
    }
}
