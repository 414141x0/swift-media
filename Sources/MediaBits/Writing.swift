// MediaBits/Writing.swift
// Puts bits together, the highest of each byte first.

/// Bits that become bytes.
public struct BitWriter: Sendable {
    /// What is written, with room behind it, and how much of it there is.
    private var room: [UInt8], used = 0
    private var held: UInt64 = 0, count = 0
    /// - Parameter capacity: How many bytes there will be, about.
    public init(capacity: Int = 64) { room = [UInt8](repeating: 0, count: max(capacity, 8)) }

    /// How many bits there are.
    public var position: Int { used &* 8 &+ count }
    /// All bytes, of which the last one ends with zeros if it isn't full.
    public var bytes: [UInt8] {
        var all = Array(room[0..<used]), left = count
        while left > 0 { all.append(UInt8(truncatingIfNeeded: left >= 8 ? held &>> UInt64(left &- 8) : held &<< UInt64(8 &- left))); left -= 8 }
        return all
    }
    /// Adds the lowest `n` bits of a number, 32 at the most.
    @inline(__always) public mutating func put(_ v: Int, _ n: Int) {
        held = held &<< UInt64(n) | UInt64(truncatingIfNeeded: v) & (1 &<< UInt64(n) &- 1); count &+= n
        if count >= 32 { flush() }
    }
    private mutating func flush() {
        if used + 4 > room.count { room += [UInt8](repeating: 0, count: room.count) }
        count &-= 32
        let v = UInt32(truncatingIfNeeded: held &>> UInt64(count)), at = used
        used &+= 4
        var s = room.mutableSpan
        var d = s.mutableBytes
        d.storeBytes(of: v, toByteOffset: at, as: UInt32.self, .bigEndian)
    }
    public mutating func put(_ v: Bool) { put(v ? 1 : 0, 1) }
    /// A number that is short if it is small: as many zeros as it has bits after its first.
    public mutating func number(_ v: Int) { let n = Int.bitWidth - (v + 1).leadingZeroBitCount; put(0, n - 1); put(v + 1, n) }
    /// The same with a sign: 0, 1, -1, 2, -2 and so on.
    public mutating func signedNumber(_ v: Int) { number(v > 0 ? 2 * v - 1 : -2 * v) }
    /// Fills up the last byte.
    public mutating func align(with bit: Int = 0) { while position & 7 != 0 { put(bit, 1) } }
}
