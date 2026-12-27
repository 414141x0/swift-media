// Film/AV1Bits.swift
// How AV1 films are read: one choice after the other, each between up to 16 ways, of which it is known how likely they are, and learnt.

import SIMDKit

/// The choices of a tile, all in one number, and the odds of each kind, which change with every choice.
struct AV1Bits: ~Escapable, ~Copyable {
    /// See `AV1Odds` for what is where.
    typealias Odds = InlineArray<7392, UInt16>
    typealias S = SIMD8<UInt16>
    var odds: Odds
    /// Whether they change.
    let adapts: Bool
    private let bytes: RawSpan
    /// The number, in its highest 16 bits, with some that follow it: so many are certain. The interval is as large as `range`.
    private var at = 0, value: UInt64 = 0, range: UInt64 = 1 << 15, count = -15

    @_lifetime(copy bytes)
    init(_ bytes: RawSpan, _ odds: Odds, adapts: Bool) { self.bytes = bytes; self.odds = odds; self.adapts = adapts; fill() }
    /// Whether far more was read than there is.
    var isShort: Bool { at > bytes.byteCount &+ 64 }

    @inline(__always) @_lifetime(self: copy self)
    private mutating func fill() {
        // All bits are the other way round, and behind the end there are zeros.
        let next = at &+ 8 <= bytes.byteCount ? bytes.load(fromByteOffset: at, as: UInt64.self, .bigEndian) : Self.last(bytes, at)
        let n = (48 &- count) &>> 3
        value |= (~next &>> UInt64(truncatingIfNeeded: 64 &- 8 &* n)) &<< UInt64(truncatingIfNeeded: 48 &- count &- 8 &* n)
        at &+= n; count &+= 8 &* n
    }
    @inline(never) private static func last(_ bytes: RawSpan, _ at: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in at..<at + 8 { v = v << 8 | (i < bytes.byteCount ? UInt64(bytes.load(fromByteOffset: i, as: UInt8.self)) : 0) }
        return v
    }
    /// Goes on with a part of the interval, and makes it as large as before.
    @inline(__always) @_lifetime(self: copy self)
    private mutating func take(from low: UInt64, to high: UInt64) {
        value &-= low &<< 48
        range = high &- low
        let n = range.leadingZeroBitCount &- 48
        value = value &<< UInt64(truncatingIfNeeded: n); range = range &<< UInt64(truncatingIfNeeded: n); count &-= n
        if count < 0 { fill() }
    }

    /// Whether something is so, for which there are own odds.
    @inline(__always) @_lifetime(self: copy self)
    mutating func flag(_ i: Int) -> Bool {
        let f = odds[i], v = (range &>> 8 &* UInt64(f &>> 6)) &>> 1 &+ 4, isSet = value &>> 48 < v
        if isSet { take(from: 0, to: v) } else { take(from: v, to: range) }
        if adapts {
            let n = odds[i &+ 1], rate = 4 &+ n &>> 4
            odds[i] = isSet ? f &+ (32768 &- f) &>> rate : f &- f &>> rate
            odds[i &+ 1] = n &+ (n < 32 ? 1 : 0)
        }
        return isSet
    }
    @inline(__always) @_lifetime(self: copy self)
    mutating func bit(_ i: Int) -> Int { flag(i) ? 1 : 0 }
    /// The same with odds that don't change.
    @_lifetime(self: copy self)
    mutating func flag(odds f: UInt64) -> Bool {
        let v = (range &>> 8 &* (f &>> 6)) &>> 1 &+ 4, isSet = value &>> 48 < v
        if isSet { take(from: 0, to: v) } else { take(from: v, to: range) }
        return isSet
    }
    /// Whether something is so that nobody can guess.
    @inline(__always) @_lifetime(self: copy self)
    mutating func half() -> UInt64 {
        let v = (range &>> 8) &<< 7 &+ 4, all: UInt64 = value &>> 48 < v ? .max : 0
        let low = v & ~all, high = range & ~all | v & all
        take(from: low, to: high)
        return all & 1
    }
    @_lifetime(self: copy self)
    mutating func number(_ n: Int) -> Int { var v = 0; for _ in 0..<n { v = v &<< 1 | Int(truncatingIfNeeded: half()) }; return v }
    /// A number below another one, with as few bits as possible.
    @_lifetime(self: copy self)
    mutating func below(_ n: Int) -> Int {
        let w = Int.bitWidth - n.leadingZeroBitCount, m = 1 << w - n, v = number(w - 1)
        return v < m ? v : v << 1 - m + number(1)
    }

    /// One of 3 or 4 ways. Which one can't be guessed, so nothing here jumps because of it: it is compared with all limits.
    @inline(__always) @_lifetime(self: copy self)
    mutating func few(_ i: Int, _ ways: Int) -> Int {
        let all = odds.span.bytes.load(fromByteOffset: 2 &* i, as: UInt64.self), r = range &>> 8, now = value &>> 48, last = UInt64(truncatingIfNeeded: ways &- 1) &* 4
        @inline(__always) func isBefore(_ v: UInt64) -> UInt64 { (now &- v) &>> 63 }
        let a = (r &* (all &>> 6 & 0x3FF)) &>> 1 &+ last, b = (r &* (all &>> 22 & 0x3FF)) &>> 1 &+ last &- 4, c = ways == 4 ? (r &* (all &>> 38 & 0x3FF)) &>> 1 &+ 4 : 0
        // The limits next to each other, with a zero at the end, are moved until those of the choice come first.
        let v = (isBefore(a) &+ isBefore(b) &+ (ways == 4 ? isBefore(c) : 0)) &<< 4, l = a | b &<< 16 | c &<< 32
        take(from: l &>> v & 0xFFFF, to: (l &<< 16 | range) &>> v & 0xFFFF)
        if adapts {
            let n = all &>> 48, f = SIMD4<UInt16>(together: all), before = SIMD4<UInt16>(together: ~(~0 &<< v))
            let new = Self.adapted(f, before, UInt16(truncatingIfNeeded: (ways == 3 ? 4 : 5) &+ n &>> 4)).together & 0xFFFF_FFFF_FFFF | (n &+ (n < 32 ? 1 : 0)) &<< 48
            var o = odds.mutableSpan, d = o.mutableBytes
            d.storeBytes(of: new, toByteOffset: 2 &* i, as: UInt64.self)
        }
        return Int(truncatingIfNeeded: v &>> 4)
    }
    /// Odds before the choice become more, the others less.
    @inline(__always) private static func adapted(_ f: SIMD4<UInt16>, _ isBefore: SIMD4<UInt16>, _ rate: UInt16) -> SIMD4<UInt16> {
        let down = SIMD4<Int16>(repeating: 0 &- Int16(truncatingIfNeeded: rate))
        return (f &+ (32768 &- f).shifted(by: down)).or(f &- f.shifted(by: down), mask: isBefore)
    }
    @inline(__always) private static func adapted(_ f: S, _ isBefore: S, _ rate: UInt16) -> S {
        let down = SIMD8<Int16>(repeating: 0 &- Int16(truncatingIfNeeded: rate))
        return (f &+ (32768 &- f).shifted(by: down)).or(f &- f.shifted(by: down), mask: isBefore)
    }
    /// What `few` does, for eight ways.
    @inline(__always) private static func limits(_ f: S, _ range: UInt64, _ ways: Int, _ first: UInt16) -> S {
        let v = S(truncatingIfNeeded: (f &>> 6).products(S(repeating: UInt16(truncatingIfNeeded: range &>> 8))) &>> 1)
        return v &+ S(repeating: UInt16(truncatingIfNeeded: ways &- 1) &* 4).subtractingClamped(S(0, 4, 8, 12, 16, 20, 24, 28) &+ first)
    }
    /// How many lanes at the beginning are all ones.
    @inline(__always) private static func count(_ m: S) -> Int { (~SIMD8<UInt8>(truncatingIfNeeded: m).together).trailingZeroBitCount &>> 3 }
    /// All ones where a number is less than another one.
    @inline(__always) private static func isLess(_ a: S, _ b: S) -> S { S.zero.replacing(with: .max, where: a .< b) }
    /// One of many ways.
    /// - Parameter step: How many numbers there are for each choice: 8 or 16.
    @inline(__always) @_lifetime(self: copy self)
    mutating func many(_ i: Int, _ ways: Int, _ step: Int) -> Int {
        let now = S(repeating: UInt16(truncatingIfNeeded: value &>> 48)), at = 2 &* i
        if step == 8 {
            let f = odds.span.bytes.load(fromByteOffset: at, as: S.self), l = Self.limits(f, range, ways, 0), isBefore = Self.isLess(now, l)
            let v = Self.count(isBefore)
            take(from: UInt64(l[v & 7]), to: v == 0 ? range : UInt64(l[(v &- 1) & 7]))
            if adapts {
                let n = f[7]
                var new = Self.adapted(f, isBefore, (ways > 3 ? 5 : 4) &+ n &>> 4), o = odds.mutableSpan, d = o.mutableBytes
                new[7] = n &+ (n < 32 ? 1 : 0)
                d.storeBytes(of: new, toByteOffset: at, as: S.self)
            }
            return v
        }
        let f = odds.span.bytes.load(fromByteOffset: at, as: SIMD16<UInt16>.self), a = Self.limits(f.lowHalf, range, ways, 0), b = Self.limits(f.highHalf, range, ways, 32), isA = Self.isLess(now, a), isB = Self.isLess(now, b)
        let v = Self.count(isA) &+ Self.count(isB), l = SIMD16(lowHalf: a, highHalf: b)
        take(from: UInt64(l[v & 15]), to: v == 0 ? range : UInt64(l[(v &- 1) & 15]))
        if adapts {
            let n = f[15], rate = (ways > 3 ? 5 : 4) &+ n &>> 4
            var high = Self.adapted(f.highHalf, isB, rate), o = odds.mutableSpan, d = o.mutableBytes
            high[7] = n &+ (n < 32 ? 1 : 0)
            d.storeBytes(of: SIMD16(lowHalf: Self.adapted(f.lowHalf, isA, rate), highHalf: high), toByteOffset: at, as: SIMD16<UInt16>.self)
        }
        return v
    }

    /// Forgets how often there was each choice, but not how likely they are.
    static func rested(_ o: Odds) -> [UInt16] {
        var a: [UInt16] = []
        a.reserveCapacity(AV1Odds.count)
        for i in 0..<AV1Odds.count { a.append(o[i]) }
        var at = 0
        for (end, step) in AV1Odds.ends { while at < end { a[at + step - 1] = 0; at += step } }
        return a
    }
}
