// MediaBits/Bits.swift
// What formats of sound and film have in common: bits, the highest of each byte first, and prefix codes. This module isn't for users of the
// package, so that it can be public and be built into whatever uses it.

/// Why something can't be read.
public enum MediaError: Error, Sendable, Equatable {
    /// It isn't what it says that it is.
    case damaged
    /// It ends too early.
    case short
    /// It is something that this package can't do.
    case unsupported
}

/// Reads a stream bit by bit. Behind its end there are only zeros, and `isShort` tells.
public struct Bits: BitwiseCopyable, ~Escapable {
    public let bytes: RawSpan
    /// The next bit.
    public var position: Int

    @inlinable @_lifetime(copy bytes)
    public init(_ bytes: RawSpan, at position: Int = 0) { self.bytes = bytes; self.position = position }

    @inlinable public var count: Int { bytes.byteCount &<< 3 }
    @inlinable public var isShort: Bool { position > count }
    @inlinable public var left: Int { count &- position }

    /// The bits ahead, from the highest one on. At least 57 of them are there.
    @inlinable @inline(__always) public var ahead: UInt64 {
        let i = position &>> 3
        let v = i &+ 8 <= bytes.byteCount ? bytes.load(fromByteOffset: i, as: UInt64.self, .bigEndian) : last(i)
        return v &<< UInt64(position & 7)
    }
    @usableFromInline func last(_ i: Int) -> UInt64 {
        var v: UInt64 = 0
        for k in 0..<8 { v = v &<< 8 | (i &+ k < bytes.byteCount ? UInt64(bytes.load(fromByteOffset: i &+ k, as: UInt8.self)) : 0) }
        return v
    }
    /// The next `n` bits, which are 32 at the most, without going on.
    @inlinable @inline(__always) public func peek(_ n: Int) -> Int { Int(truncatingIfNeeded: (ahead &>> 1) &>> UInt64(63 &- n)) }
    @inlinable @inline(__always) @_lifetime(self: copy self) public mutating func skip(_ n: Int) { position &+= n }
    @inlinable @inline(__always) @_lifetime(self: copy self)
    public mutating func take(_ n: Int) -> Int { let v = peek(n); position &+= n; return v }
    @inlinable @inline(__always) @_lifetime(self: copy self)
    public mutating func flag() -> Bool { take(1) != 0 }
    /// A number with a sign, as the two's complement of `n` bits.
    @inlinable @inline(__always) @_lifetime(self: copy self)
    public mutating func signed(_ n: Int) -> Int { n == 0 ? 0 : Int(Int64(bitPattern: ahead) &>> Int64(64 &- n)) &+ advance(n) }
    @inlinable @inline(__always) @_lifetime(self: copy self) mutating func advance(_ n: Int) -> Int { position &+= n; return 0 }
    /// How many zeros there are before the next one, which is skipped as well.
    @inlinable @inline(__always) @_lifetime(self: copy self)
    public mutating func zeros() -> Int {
        var n = 0
        while true {
            let z = ahead.leadingZeroBitCount
            if z < 57 { position &+= z &+ 1; return n &+ z }
            n &+= 57; position &+= 57
            if position > count { return n }
        }
    }
    @inlinable @_lifetime(self: copy self) public mutating func align() { position = (position &+ 7) & ~7 }
}

/// Prefix codes with values, found with one or two looks into a table.
public struct Codes: Sendable {
    /// The first `1 << width` entries are for the next bits. An entry is a value and the length of its code, or where a further table begins
    /// and how many bits that looks at.
    public var entries: [UInt32]
    public let width: Int

    /// - Parameters:
    ///   - codes: The code of each value, and how long it is. Those of no length don't exist.
    ///   - value: What is found instead of the number of a code, of up to 23 bits.
    public init(_ codes: [(code: UInt32, length: Int)], width: Int, _ value: (Int) -> Int = { $0 }) {
        self.width = width
        entries = [UInt32](repeating: 0, count: 1 << width)
        // How many bits come after the first ones.
        var longest = [Int](repeating: 0, count: 1 << width)
        for c in codes where c.length > width { let h = Int(c.code >> UInt32(c.length - width)); longest[h] = max(longest[h], c.length - width) }
        for h in longest.indices where longest[h] > 0 {
            entries[h] = 0x8000_0000 | UInt32(entries.count) << 8 | UInt32(longest[h])
            entries += [UInt32](repeating: 0, count: 1 << longest[h])
        }
        for (v, c) in codes.enumerated() where c.length > 0 {
            let e = UInt32(value(v)) << 8 | UInt32(c.length)
            if c.length <= width {
                let first = Int(c.code) << (width - c.length)
                for i in first..<first + 1 << (width - c.length) { entries[i] = e }
            } else {
                let more = c.length - width, h = Int(c.code >> UInt32(more)), start = Int(entries[h] >> 8 & 0x7F_FFFF), rest = longest[h] - more
                let first = start + (Int(c.code) & (1 << more - 1)) << rest
                for i in first..<first + 1 << rest { entries[i] = e }
            }
        }
    }
    /// The next value, or -1 if there is no such code.
    @inlinable @inline(__always) public func next(_ bits: inout Bits) -> Int { Self.next(&bits, entries.span, width) }
    @inlinable @inline(__always) public static func next(_ bits: inout Bits, _ entries: borrowing Span<UInt32>, _ width: Int) -> Int {
        let a = bits.ahead
        var e = entries[Int(truncatingIfNeeded: a &>> UInt64(64 &- width))]
        if e & 0x8000_0000 != 0 { e = entries[Int(e &>> 8 & 0x7F_FFFF) &+ Int(truncatingIfNeeded: (a &<< UInt64(width)) &>> UInt64(64 &- Int(e & 255)))] }
        bits.position &+= Int(e & 255)
        return e == 0 ? -1 : Int(e &>> 8)
    }
}

/// Reads a stream bit by bit, the lowest of each byte first. Behind its end there are only zeros, and `isShort` tells.
public struct LowBits: BitwiseCopyable, ~Escapable {
    public let bytes: RawSpan
    /// The next bit.
    public var position: Int
    @inlinable @_lifetime(copy bytes) public init(_ bytes: RawSpan, at position: Int = 0) { self.bytes = bytes; self.position = position }
    @inlinable public var isShort: Bool { position > bytes.byteCount &<< 3 }
    /// The bits ahead, the next one lowest. At least 57 of them are there.
    @inlinable @inline(__always) public var ahead: UInt64 {
        let i = position &>> 3
        return (i &+ 8 <= bytes.byteCount ? bytes.load(fromByteOffset: i, as: UInt64.self, .littleEndian) : last(i)) &>> UInt64(position & 7)
    }
    @usableFromInline func last(_ i: Int) -> UInt64 {
        var v: UInt64 = 0
        for k in 0..<8 where i &+ k < bytes.byteCount { v |= UInt64(bytes.load(fromByteOffset: i &+ k, as: UInt8.self)) &<< UInt64(8 &* k) }
        return v
    }
    /// The next `n` bits, which are 32 at the most.
    @inlinable @inline(__always) @_lifetime(self: copy self)
    public mutating func take(_ n: Int) -> Int { let v = ahead & (1 &<< UInt64(n) &- 1); position &+= n; return Int(truncatingIfNeeded: v) }
    @inlinable @inline(__always) @_lifetime(self: copy self) public mutating func flag() -> Bool { take(1) != 0 }
}
