// Film/LikelyBits.swift
// How the films of the web are read: a range that gets smaller with each bit, of which it is known how likely it was.

/// Bits of which each says how likely it was, all in one number.
struct LikelyBits: BitwiseCopyable, ~Escapable {
    /// Where to go on reading.
    struct Place: Sendable { fileprivate(set) var at = 0, value: UInt64 = 0, range: UInt64 = 255, count = 0 }

    let bytes: RawSpan
    /// The number, from the highest bit on, and how many bits of it are certain. The interval is as large as `range`, in its first eight bits.
    var at: Int, value: UInt64, range: UInt64, count: Int
    @_lifetime(copy bytes)
    init(_ bytes: RawSpan, _ p: Place = Place()) { self.bytes = bytes; at = p.at; value = p.value; range = p.range; count = p.count }
    var place: Place { Place(at: at, value: value, range: range, count: count) }
    var isShort: Bool { at &- count &>> 3 > bytes.byteCount &+ 8 }

    /// Makes sure that there are enough for seven bits, whatever their odds.
    @inline(__always) @_lifetime(self: copy self)
    mutating func fill() {
        if at &+ 8 <= bytes.byteCount {
            value |= bytes.load(fromByteOffset: at, as: UInt64.self, .bigEndian) &>> UInt64(count)
            at &+= (63 &- count) &>> 3; count |= 56
        } else { (at, value, count) = Self.slowly(bytes, at, value, count) }
    }
    @inline(never) private static func slowly(_ bytes: RawSpan, _ from: Int, _ old: UInt64, _ n: Int) -> (Int, UInt64, Int) {
        var at = from, value = old, count = n
        while count < 56 {
            // Behind the end there are zeros.
            if at < bytes.byteCount { value |= UInt64(bytes.load(fromByteOffset: at, as: UInt8.self)) &<< UInt64(56 &- count) }
            at &+= 1; count &+= 8
        }
        return (at, value, count)
    }
    /// - Parameter p: How likely it is that the bit isn't set, of 256.
    @inline(__always) @_lifetime(self: copy self)
    mutating func next(_ p: UInt8) -> Bool { if count < 8 { fill() }; return ready(UInt64(p)) }
    /// The same where it is known that there are enough.
    @inline(__always) @_lifetime(self: copy self)
    mutating func ready(_ p: UInt64) -> Bool {
        let s = split(p)
        if isAbove(s) { takeUpper(s); return true }
        takeLower(s)
        return false
    }
    // What `ready` does, step by step. Those who go different ways afterwards call these themselves, one in each way: then nobody has to wait
    // for the answer, since the processor guesses it most of the time.
    @inline(__always) func split(_ p: UInt64) -> UInt64 { (range &* p &+ (256 &- p)) &>> 8 }
    @inline(__always) func isAbove(_ split: UInt64) -> Bool { value >= split &<< 56 }
    /// The interval keeps its upper part, and is made as large as it was.
    @inline(__always) @_lifetime(self: copy self)
    mutating func takeUpper(_ split: UInt64) { value &-= split &<< 56; range &-= split; let n = range.leadingZeroBitCount &- 56; value = value &<< UInt64(truncatingIfNeeded: n); range = range &<< UInt64(truncatingIfNeeded: n); count &-= n }
    @inline(__always) @_lifetime(self: copy self)
    mutating func takeLower(_ split: UInt64) { let n = split.leadingZeroBitCount &- 56; value = value &<< UInt64(truncatingIfNeeded: n); range = split &<< UInt64(truncatingIfNeeded: n); count &-= n }
    @inline(__always) @_lifetime(self: copy self)
    mutating func bit(_ p: UInt8) -> Int { next(p) ? 1 : 0 }
    @_lifetime(self: copy self)
    mutating func number(_ n: Int) -> Int { var v = 0; for _ in 0..<n { v = v &<< 1 | bit(128) }; return v }
    @_lifetime(self: copy self)
    mutating func signed(_ n: Int) -> Int { let v = number(n); return next(128) ? 0 &- v : v }
    /// Nobody can guess a sign.
    @inline(__always) @_lifetime(self: copy self)
    mutating func signed(_ v: Int32) -> Int32 {
        // Half of the interval, so that it is made larger by one bit, or not at all if it is the upper half of an odd one.
        let split = (range &+ 1) &>> 1, isSet = value >= split &<< 56, all: UInt64 = isSet ? .max : 0
        value &-= split &<< 56 & all; range = isSet ? range &- split : split
        let n = range.leadingZeroBitCount &- 56
        value = value &<< UInt64(truncatingIfNeeded: n); range = range &<< UInt64(truncatingIfNeeded: n); count &-= n
        let sign = Int32(truncatingIfNeeded: all)
        return (v ^ sign) &- sign
    }
    /// Many numbers are only there if a bit says so.
    @_lifetime(self: copy self)
    mutating func maybe(_ n: Int) -> Int { next(128) ? signed(n) : 0 }
}
